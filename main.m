#import <UIKit/UIKit.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <arpa/inet.h>
#import <sys/socket.h>
#import <unistd.h>
#import <poll.h>
#import <errno.h>
#import "Frames.h"

static NSString *const host = @"192.168.1.101";
static NSURL *endpoint(NSString *path) {
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://%@/api/2/%@",host,path]];
}
// Called only on a worker queue. Serial control requests preserve start/stop ordering.
static BOOL sendCameraCommand(NSString *path, NSDictionary *body) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint(path)];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 5;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        ok = !err && status >= 200 && status < 300;
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return ok;
}

static BOOL streamControl(BOOL start) {
    NSDictionary *body = start ? @{@"viewfinder_active":@YES, @"viewfinder_streaming_port":@4001} : @{@"viewfinder_active":@NO};
    return sendCameraCommand(@"viewfinder", body);
}

@interface Live : UIViewController
@property(atomic) NSUInteger generation;
@property(nonatomic,strong) UIImageView *picture;
@property(nonatomic,strong) UILabel *status;
@property(nonatomic,strong) UIButton *startButton;
@property(nonatomic,strong) dispatch_queue_t worker;
@end
@implementation Live
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Live view";
    self.worker = dispatch_queue_create("camera.viewfinder", DISPATCH_QUEUE_SERIAL);
    self.view.backgroundColor = UIColor.blackColor;
    self.picture = [UIImageView new];
    self.picture.contentMode = UIViewContentModeScaleAspectFit;
    self.status = [UILabel new];
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.textColor = UIColor.whiteColor;
    self.status.numberOfLines = 0;
    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"Connect to Bandit" forState:UIControlStateNormal];
    [self.startButton addTarget:self action:@selector(connect) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.picture,self.status,self.startButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[[stack.topAnchor constraintEqualToAnchor:g.topAnchor],[stack.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],[stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],[stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12]]];
    [self.picture setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stop) name:UIApplicationDidEnterBackgroundNotification object:nil];
}
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [self stop]; }
- (void)stop { self.generation++; self.picture.image=nil; self.status.text=@"Join the camera’s Wi-Fi, then connect."; self.startButton.hidden=NO; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; self.status.text=@"Join the camera’s Wi-Fi, then connect."; }
- (void)connect {
    NSUInteger run = ++self.generation;
    self.startButton.hidden=YES; self.status.text=@"Connecting…";
    dispatch_async(self.worker, ^{
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        struct sockaddr_in local = {.sin_len=sizeof(struct sockaddr_in),.sin_family=AF_INET,.sin_port=htons(4001),.sin_addr={.s_addr=htonl(INADDR_ANY)}};
        struct timeval timeout = {.tv_usec=250000};
        int bufferSize = 262144;
        FrameBuffer *frame = calloc(1,sizeof(FrameBuffer));
        BOOL ready = fd >= 0 && frame && setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout)) == 0 && bind(fd,(struct sockaddr *)&local,sizeof(local)) == 0;
        if (ready) setsockopt(fd,SOL_SOCKET,SO_RCVBUF,&bufferSize,sizeof(bufferSize));
        BOOL requested = ready && self.generation == run;
        BOOL active = requested && streamControl(YES);
        NSTimeInterval last = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval displayTime = 0;
        while (active && self.generation == run && NSProcessInfo.processInfo.systemUptime-last < 10) {
            @autoreleasepool {
                uint8_t packet[65536];
                struct sockaddr_in sender = {0}; socklen_t slen=sizeof(sender);
                ssize_t n=recvfrom(fd,packet,sizeof(packet),0,(struct sockaddr *)&sender,&slen);
                if (n<=0 || sender.sin_addr.s_addr != inet_addr(host.UTF8String)) continue;
                size_t length=assemble(frame,packet,(size_t)n);
                if (!length) continue;
                last=NSProcessInfo.processInfo.systemUptime;
                if (last-displayTime < 1.0/25) continue;
                displayTime=last;
                UIImage *image=[UIImage imageWithData:[NSData dataWithBytes:frame->bytes length:length]];
                if (image) dispatch_sync(dispatch_get_main_queue(), ^{
                    if (run == self.generation) { self.picture.image=image; self.status.text=nil; }
                });
            }
        }
        if (active) streamControl(NO);
        if (fd>=0) close(fd);
        free(frame);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (run==self.generation) {
                self.status.text=@"No live picture. Check camera Wi-Fi and Local Network access, then reconnect.";
                self.startButton.hidden=NO;
            }
        });
    });
}
@end

@interface RecordingPlayer : AVPlayerViewController
@property(nonatomic,strong) NSURL *movie;
@end

@implementation RecordingPlayer
- (void)dealloc {
    if (_movie) [NSFileManager.defaultManager removeItemAtURL:_movie error:NULL];
}
@end

// TomTom preview protocol: 20-byte big-endian header, JPEG or AAC payload.
static uint32_t previewWord(const uint8_t *bytes) {
    uint32_t value;
    memcpy(&value, bytes, sizeof(value));
    return ntohl(value);
}

static dispatch_queue_t previewQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("camera.recording-preview", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

@interface ClipPreview : UIViewController
@property(nonatomic,copy) NSString *clipID;
@property(nonatomic,copy) dispatch_block_t openOriginal;
@property(atomic) BOOL stopped;
@property(nonatomic,strong) UIImageView *picture;
@property(nonatomic,strong) UILabel *message;
@end

@implementation ClipPreview
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Recording preview";
    self.view.backgroundColor = UIColor.blackColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(closePreview)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Full video" style:UIBarButtonItemStylePlain target:self action:@selector(fullVideo)];
    self.picture = [UIImageView new];
    self.picture.contentMode = UIViewContentModeScaleAspectFit;
    [self.picture setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
    self.message = [UILabel new];
    self.message.text = @"Connecting to the camera…";
    self.message.textAlignment = NSTextAlignmentCenter;
    self.message.textColor = UIColor.whiteColor;
    self.message.numberOfLines = 0;
    UIStackView *layout = [[UIStackView alloc] initWithArrangedSubviews:@[self.picture,self.message]];
    layout.axis = UILayoutConstraintAxisVertical;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:layout];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [layout.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
        [layout.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [layout.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12]
    ]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(background:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    dispatch_async(previewQueue(), ^{ [self receivePreview]; });
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    self.stopped = YES;
}

- (void)background:(NSNotification *)notification {
    self.stopped = YES;
    self.message.text = @"Preview stopped. Close and reopen to play again.";
}

- (void)closePreview {
    self.stopped = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)fullVideo {
    self.stopped = YES;
    dispatch_block_t original = self.openOriginal;
    [self dismissViewControllerAnimated:YES completion:^{
        dispatch_async(previewQueue(), ^{ dispatch_async(dispatch_get_main_queue(), original); });
    }];
}

- (BOOL)readBytes:(void *)buffer length:(size_t)length socket:(int)socketFD {
    uint8_t *cursor = buffer;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 8;
    while (length && !self.stopped && NSProcessInfo.processInfo.systemUptime < deadline) {
        struct pollfd descriptor = {.fd=socketFD, .events=POLLIN};
        int result = poll(&descriptor, 1, 250);
        if (result < 0 && errno != EINTR) return NO;
        if (result <= 0) continue;
        ssize_t count = recv(socketFD, cursor, length, MSG_DONTWAIT);
        if (count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (count <= 0) return NO;
        cursor += count;
        length -= (size_t)count;
    }
    return length == 0;
}

- (NSString *)playFramesFromSocket:(int)socketFD {
    uint32_t firstPTS = 0;
    NSTimeInterval playbackStart = 0;
    BOOL displayed = NO;
    while (!self.stopped) {
        @autoreleasepool {
            uint8_t header[20];
            if (![self readBytes:header length:sizeof(header) socket:socketFD]) break;
            uint32_t type = previewWord(header + 4);
            uint32_t length = previewWord(header + 8);
            uint32_t pts = previewWord(header + 12);
            if (type == 127) continue;
            if (type == 128 && displayed) return @"Preview ended.";
            if ((type != 0 && type != 1) || !length || length > 4 * 1024 * 1024) break;
            NSMutableData *payload = [NSMutableData dataWithLength:length];
            if (![self readBytes:payload.mutableBytes length:length socket:socketFD]) break;
            if (type == 1) continue;
            UIImage *frame = [UIImage imageWithData:payload];
            if (!frame) continue;
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (!displayed || pts < firstPTS) {
                firstPTS = pts;
                playbackStart = now;
            }
            NSTimeInterval frameTime = (pts - firstPTS) / 90000.0;
            NSTimeInterval delay = playbackStart + frameTime - now;
            if (delay < -0.5 || delay > 2) {
                playbackStart = now - frameTime;
                delay = 0;
            }
            while (delay > 0 && !self.stopped) {
                [NSThread sleepForTimeInterval:MIN(0.05, delay)];
                delay = playbackStart + frameTime - NSProcessInfo.processInfo.systemUptime;
            }
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (!self.stopped) {
                    self.picture.image = frame;
                    self.message.text = @"Video preview · Full video includes audio";
                }
            });
            displayed = YES;
        }
    }
    return @"Preview unavailable. Tap Full video to download and play the recording.";
}

- (void)receivePreview {
    if (self.stopped) return;
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    int connection = -1;
    uint16_t port = 4010;
    BOOL requested = NO;
    NSString *message = @"Preview unavailable. Tap Full video to download and play the recording.";
    if (listener >= 0) {
        int reuse = 1;
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
        for (; port <= 4099; port++) {
            struct sockaddr_in address = {.sin_len=sizeof(address), .sin_family=AF_INET,
                .sin_port=htons(port), .sin_addr={.s_addr=htonl(INADDR_ANY)}};
            if (bind(listener, (struct sockaddr *)&address, sizeof(address)) == 0) break;
        }
        if (port <= 4099 && listen(listener, 1) == 0 && !self.stopped) {
            requested = YES;
            if (sendCameraCommand(@"preview", @{@"id":self.clipID, @"preview_port":@(port), @"preview_active":@YES})) {
                NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 8;
                while (!self.stopped && NSProcessInfo.processInfo.systemUptime < deadline) {
                    struct pollfd descriptor = {.fd=listener, .events=POLLIN};
                    if (poll(&descriptor, 1, 250) <= 0 || !(descriptor.revents & POLLIN)) continue;
                    struct sockaddr_in peer = {0};
                    socklen_t size = sizeof(peer);
                    connection = accept(listener, (struct sockaddr *)&peer, &size);
                    if (connection < 0) break;
                    if (peer.sin_addr.s_addr == inet_addr(host.UTF8String)) break;
                    close(connection);
                    connection = -1;
                }
                if (connection >= 0) message = [self playFramesFromSocket:connection];
            }
        }
        if (connection >= 0) close(connection);
        close(listener);
    }
    if (requested) {
        sendCameraCommand(@"preview", @{@"id":self.clipID, @"preview_port":@(port), @"preview_active":@NO});
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.stopped) self.message.text = message;
    });
}
@end

@interface Clips : UITableViewController
@property(nonatomic,copy) NSArray *clips;
@property(nonatomic) NSUInteger generation;
@end
@implementation Clips
- (void)viewDidLoad {
    [super viewDidLoad]; self.title=@"Recordings";
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];
    [self refresh];
}
- (void)refresh {
    NSUInteger run=++self.generation;
    self.navigationItem.prompt=@"Reading camera…";
    [self page:0 collected:[NSMutableArray array] run:run];
}
- (void)page:(NSUInteger)offset collected:(NSMutableArray *)clips run:(NSUInteger)run {
    NSURL *url=endpoint([NSString stringWithFormat:@"videos?offset=%lu&count=30",(unsigned long)offset]);
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id page=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (run!=self.generation) return;
            if (![page isKindOfClass:NSDictionary.class] || ![page[@"total"] isKindOfClass:NSNumber.class]) {
                self.navigationItem.prompt=@"Check camera Wi-Fi and tap refresh."; return;
            }
            NSArray *items=page[@"items"];
            if (![items isKindOfClass:NSArray.class]) items=@[];
            for (id clip in items)
                if ([clip isKindOfClass:NSDictionary.class] && [clip[@"id"] isKindOfClass:NSString.class] && [clip[@"path"] isKindOfClass:NSString.class]) [clips addObject:clip];
            NSUInteger next=offset+items.count;
            if (items.count && next<[page[@"total"] unsignedIntegerValue]) { [self page:next collected:clips run:run]; return; }
            self.clips=clips; self.navigationItem.prompt=clips.count ? nil : @"No recordings on camera.";
            [self.tableView reloadData];
        });
    }] resume];
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return self.clips.count; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    UITableViewCell *cell=[table dequeueReusableCellWithIdentifier:@"clip"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"clip"];
    NSDictionary *clip=self.clips[index.row];
    cell.textLabel.text=[clip[@"path"] lastPathComponent];
    cell.detailTextLabel.text=[NSString stringWithFormat:@"%@ · %.1f s",clip[@"resolution"] ?: @"Video",[clip[@"length_secs"] doubleValue]];
    cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator; return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    [table deselectRowAtIndexPath:index animated:YES];
    NSString *clipID = self.clips[index.row][@"id"];
    ClipPreview *preview = [ClipPreview new];
    preview.clipID = clipID;
    __weak typeof(self) weakSelf = self;
    preview.openOriginal = ^{ [weakSelf downloadRecording:clipID]; };
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:preview];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)downloadRecording:(NSString *)clipID {
    NSString *identifier = [clipID stringByAddingPercentEncodingWithAllowedCharacters:
        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
    NSURL *url = endpoint([NSString stringWithFormat:@"videos/%@/contents", identifier]);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Accept"];
    UIAlertController *progress = [UIAlertController alertControllerWithTitle:@"Loading recording…"
        message:@"Keep your iPhone connected to the Bandit Wi-Fi." preferredStyle:UIAlertControllerStyleAlert];
    __weak UIAlertController *weakProgress = progress;
    NSURLSessionDownloadTask *download = [NSURLSession.sharedSession downloadTaskWithRequest:request
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSError *fileError = nil;
        NSURL *movie = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[NSString stringWithFormat:@"Bandit-%@.mp4", NSUUID.UUID.UUIDString]];
        BOOL saved = !error && location && status == 200 &&
            [NSFileManager.defaultManager moveItemAtURL:location toURL:movie error:&fileError];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *dialog = weakProgress;
            if (error.code == NSURLErrorCancelled || !dialog.presentingViewController) {
                if (saved) [NSFileManager.defaultManager removeItemAtURL:movie error:NULL];
                return;
            }
            [dialog dismissViewControllerAnimated:YES completion:^{
                if (!saved) {
                    NSString *message = error.localizedDescription ?: fileError.localizedDescription ?:
                        [NSString stringWithFormat:@"The camera returned HTTP %ld.", (long)status];
                    UIAlertController *failure = [UIAlertController alertControllerWithTitle:@"Couldn’t load recording"
                        message:message preferredStyle:UIAlertControllerStyleAlert];
                    [failure addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:failure animated:YES completion:nil];
                    return;
                }
                RecordingPlayer *screen = [RecordingPlayer new];
                screen.movie = movie;
                screen.player = [AVPlayer playerWithURL:movie];
                [self presentViewController:screen animated:YES completion:^{ [screen.player play]; }];
            }];
        });
    }];
    [progress addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction *action) { [download cancel]; }]];
    [self presentViewController:progress animated:YES completion:^{ [download resume]; }];
}
@end
@interface App : UIResponder <UIApplicationDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation App
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    Live *live=[Live new]; Clips *clips=[Clips new];
    UINavigationController *first=[[UINavigationController alloc] initWithRootViewController:live];
    UINavigationController *second=[[UINavigationController alloc] initWithRootViewController:clips];
    first.tabBarItem=[[UITabBarItem alloc] initWithTitle:@"Live" image:[UIImage systemImageNamed:@"viewfinder"] tag:0];
    second.tabBarItem=[[UITabBarItem alloc] initWithTitle:@"Recordings" image:[UIImage systemImageNamed:@"film"] tag:1];
    UITabBarController *tabs=[UITabBarController new]; tabs.viewControllers=@[first,second];
    self.window=[[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds]; self.window.rootViewController=tabs;
    [self.window makeKeyAndVisible]; return YES;
}
@end
int main(int argc,char **argv) { @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(App.class)); } }
