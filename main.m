#import <UIKit/UIKit.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
@import AudioToolbox;
#import <arpa/inet.h>
#import <sys/socket.h>
#import <unistd.h>
#import <poll.h>
#import <errno.h>
#import <math.h>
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

@interface RecordingPlayer : UIViewController
@property(nonatomic,strong) NSURL *movie;
@property(nonatomic,strong) AVPlayerViewController *playerScreen;
- (void)play;
@end

@implementation RecordingPlayer
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Full video";
    self.view.backgroundColor = UIColor.blackColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Back to Recordings" style:UIBarButtonItemStylePlain
        target:self action:@selector(backToRecordings)];

    self.playerScreen = [AVPlayerViewController new];
    self.playerScreen.player = [AVPlayer playerWithURL:self.movie];
    [self addChildViewController:self.playerScreen];
    UIView *playerView = self.playerScreen.view;
    playerView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:playerView];
    UILayoutGuide *safeArea = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [playerView.topAnchor constraintEqualToAnchor:safeArea.topAnchor],
        [playerView.bottomAnchor constraintEqualToAnchor:safeArea.bottomAnchor],
        [playerView.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor],
        [playerView.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor]
    ]];
    [self.playerScreen didMoveToParentViewController:self];
}

- (void)play {
    [self.playerScreen.player play];
}

- (void)backToRecordings {
    [self.playerScreen.player pause];
    [self.playerScreen.player replaceCurrentItemWithPlayerItem:nil];
    [self dismissViewControllerAnimated:YES completion:nil];
}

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

// Preview audio arrives as ADTS-wrapped AAC. AudioQueue takes the AAC payload.
static void previewAudioPlayed(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    AudioQueueFreeBuffer(queue, buffer);
    dispatch_semaphore_signal((__bridge dispatch_semaphore_t)context);
}

@interface PreviewAudio : NSObject
- (BOOL)enqueue:(NSData *)payload;
- (void)finish;
@end

@implementation PreviewAudio {
    AudioQueueRef _queue;
    dispatch_semaphore_t _completedBuffers;
    NSUInteger _pendingBuffers;
    BOOL _started;
    BOOL _sessionActive;
}

- (instancetype)init {
    self = [super init];
    if (self) _completedBuffers = dispatch_semaphore_create(0);
    return self;
}

- (void)dealloc {
    if (_queue) AudioQueueDispose(_queue, true);
    if (_sessionActive) [AVAudioSession.sharedInstance setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
}

- (BOOL)configureWithProfile:(unsigned)profile rateIndex:(unsigned)rateIndex channels:(unsigned)channels {
    static const double rates[] = {96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350};
    if (profile != 2 || rateIndex >= sizeof(rates)/sizeof(rates[0]) || !channels || channels > 2) return NO;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (![session setCategory:AVAudioSessionCategoryPlayback error:NULL] ||
        ![session setActive:YES error:NULL]) return NO;
    _sessionActive = YES;
    AudioStreamBasicDescription format = {
        .mSampleRate = rates[rateIndex],
        .mFormatID = kAudioFormatMPEG4AAC,
        .mFramesPerPacket = 1024,
        .mChannelsPerFrame = channels
    };
    if (AudioQueueNewOutput(&format, previewAudioPlayed, (__bridge void *)_completedBuffers, NULL, NULL, 0, &_queue) != noErr) return NO;
    uint8_t config[] = {(uint8_t)((profile << 3) | (rateIndex >> 1)),
        (uint8_t)(((rateIndex & 1) << 7) | (channels << 3))};
    AudioQueueSetProperty(_queue, kAudioQueueProperty_MagicCookie, config, sizeof(config));
    return YES;
}

- (BOOL)enqueue:(NSData *)payload {
    const uint8_t *bytes = payload.bytes;
    if (payload.length < 7 || bytes[0] != 0xff || (bytes[1] & 0xf6) != 0xf0) return NO;
    unsigned headerLength = (bytes[1] & 1) ? 7 : 9;
    unsigned frameLength = ((bytes[3] & 3) << 11) | (bytes[4] << 3) | (bytes[5] >> 5);
    if (frameLength <= headerLength || frameLength > payload.length) return NO;
    if (!_queue && ![self configureWithProfile:(bytes[2] >> 6) + 1
                 rateIndex:(bytes[2] >> 2) & 15 channels:((bytes[2] & 1) << 2) | (bytes[3] >> 6)]) return NO;
    while (_pendingBuffers && dispatch_semaphore_wait(_completedBuffers, DISPATCH_TIME_NOW) == 0) {
        _pendingBuffers--;
    }
    if (_pendingBuffers >= 16) {
        if (dispatch_semaphore_wait(_completedBuffers, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC))) return NO;
        _pendingBuffers--;
    }
    unsigned packetLength = frameLength - headerLength;
    AudioQueueBufferRef buffer = NULL;
    OSStatus status = AudioQueueAllocateBuffer(_queue, packetLength, &buffer);
    if (status == noErr) {
        memcpy(buffer->mAudioData, bytes + headerLength, packetLength);
        buffer->mAudioDataByteSize = packetLength;
        AudioStreamPacketDescription packet = {.mDataByteSize = packetLength};
        status = AudioQueueEnqueueBuffer(_queue, buffer, 1, &packet);
        if (status != noErr) AudioQueueFreeBuffer(_queue, buffer);
    }
    if (status != noErr) return NO;
    _pendingBuffers++;
    if (!_started) _started = AudioQueueStart(_queue, NULL) == noErr;
    return _started;
}

- (void)finish {
    if (_started) {
        AudioQueueStop(_queue, false);
        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC);
        while (_pendingBuffers && dispatch_semaphore_wait(_completedBuffers, deadline) == 0) {
            _pendingBuffers--;
        }
    }
}
@end

// The camera groups recorded samples by offset_msecs.
static NSNumber *finiteNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && isfinite([value doubleValue]) ? value : nil;
}

typedef struct { double x, y, z; } GVector;
static GVector gSubtract(GVector a, GVector b) {
    return (GVector){a.x - b.x, a.y - b.y, a.z - b.z};
}

static GVector gScale(GVector v, double factor) {
    return (GVector){v.x * factor, v.y * factor, v.z * factor};
}

static double gDot(GVector a, GVector b) {
    return a.x*b.x + a.y*b.y + a.z*b.z;
}

static GVector gCross(GVector a, GVector b) {
    return (GVector){a.y*b.z - a.z*b.y, a.z*b.x - a.x*b.z, a.x*b.y - a.y*b.x};
}

static BOOL gAxes(GVector still, GVector accelerating, GVector *forward, GVector *side) {
    double gravity = sqrt(gDot(still, still));
    if (gravity < 0.7 || gravity > 1.3) return NO;
    GVector vertical = gScale(still, 1/gravity);
    GVector change = gSubtract(accelerating, still);
    GVector horizontal = gSubtract(change, gScale(vertical, gDot(change, vertical)));
    double magnitude = sqrt(gDot(horizontal, horizontal));
    if (magnitude < 0.08) return NO;
    *forward = gScale(horizontal, 1/magnitude);
    *side = gCross(vertical, *forward);
    return YES;
}

static BOOL readGVector(id value, GVector *result) {
    if (![value isKindOfClass:NSArray.class] || [value count] != 3) return NO;
    NSNumber *x = finiteNumber(value[0]), *y = finiteNumber(value[1]), *z = finiteNumber(value[2]);
    if (!x || !y || !z) return NO;
    *result = (GVector){x.doubleValue, y.doubleValue, z.doubleValue};
    return YES;
}

static NSArray *storeGVector(GVector v) {
    return @[@(v.x), @(v.y), @(v.z)];
}

static NSString *const gCalibrationKey = @"BanditRallyGCalibration";

static void collectTelemetry(id input, NSMutableArray *speed, NSMutableArray *acceleration, NSUInteger depth) {
    if (depth > 5) return;
    if ([input isKindOfClass:NSArray.class]) {
        for (id entry in input) collectTelemetry(entry, speed, acceleration, depth + 1);
        return;
    }
    if (![input isKindOfClass:NSDictionary.class]) return;
    NSDictionary *row = input;
    NSNumber *timestamp = finiteNumber(row[@"offset_msecs"]);
    if (!timestamp) {
        for (NSString *key in @[@"items", @"samples", @"sensors", @"sensor_data", @"data"]) {
            if (row[key]) collectTelemetry(row[key], speed, acceleration, depth + 1);
        }
        return;
    }
    if (timestamp.doubleValue < 0) return;
    NSNumber *time = @(timestamp.doubleValue / 1000.0);
    id gps = row[@"gnss"];
    if ([gps isKindOfClass:NSArray.class]) {
        for (id fix in [gps reverseObjectEnumerator]) {
            if (![fix isKindOfClass:NSDictionary.class]) continue;
            NSNumber *metersPerSecond = finiteNumber(fix[@"speed_mps"]);
            BOOL valid = [fix[@"mode"] isEqual:@"2D"] || [fix[@"mode"] isEqual:@"3D"];
            id value = valid && metersPerSecond && metersPerSecond.doubleValue >= 0
                ? @(metersPerSecond.doubleValue * 3.6) : NSNull.null;
            [speed addObject:@{@"time":time, @"value":value}];
            break;
        }
    }
    id vectors = row[@"accel_mg"];
    if ([vectors isKindOfClass:NSArray.class]) {
        double sum = 0;
        GVector axes = {0};
        NSUInteger count = 0;
        for (id vector in vectors) {
            if (![vector isKindOfClass:NSArray.class] || [vector count] != 3) continue;
            NSNumber *x = finiteNumber(vector[0]), *y = finiteNumber(vector[1]), *z = finiteNumber(vector[2]);
            if (!x || !y || !z) continue;
            double load = hypot(hypot(x.doubleValue, y.doubleValue), z.doubleValue) / 1000.0;
            if (!isfinite(load)) continue;
            sum += load;
            axes.x += x.doubleValue / 1000.0;
            axes.y += y.doubleValue / 1000.0;
            axes.z += z.doubleValue / 1000.0;
            count++;
        }
        if (count) {
            [acceleration addObject:@{@"time":time, @"value":@(sum / count),
                @"vector":storeGVector(gScale(axes, 1.0/count))}];
        }
    }
}

static NSArray *telemetryFromData(NSData *data) {
    NSMutableArray *speed = [NSMutableArray array], *acceleration = [NSMutableArray array];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (json) {
        collectTelemetry(json, speed, acceleration, 0);
    } else if (data.length) {
        NSString *lines = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        [lines enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            id row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            collectTelemetry(row, speed, acceleration, 0);
        }];
    }
    NSSortDescriptor *order = [NSSortDescriptor sortDescriptorWithKey:@"time" ascending:YES];
    [speed sortUsingDescriptors:@[order]];
    [acceleration sortUsingDescriptors:@[order]];
    return @[speed, acceleration];
}

static NSDictionary *telemetrySample(NSArray<NSDictionary *> *series, NSTimeInterval position) {
    NSUInteger left = 0, right = series.count;
    while (left < right) {
        NSUInteger middle = left + (right - left) / 2;
        if ([series[middle][@"time"] doubleValue] <= position) left = middle + 1;
        else right = middle;
    }
    if (left == 0 || position - [series[left - 1][@"time"] doubleValue] > 3) return nil;
    return series[left - 1];
}

// First sustained movement after a confirmed stop. Times are clip seconds.
static NSNumber *firstMovement(NSArray *series) {
    double stop=-1, start=-1, last=-1, armed=-1;
    for (NSDictionary *row in series) {
        double t=[row[@"time"] doubleValue];
        NSNumber *speed=finiteNumber(row[@"value"]);
        if (t-last>2.5 || !speed) stop=start=armed=-1;
        last=t;
        if (!speed) continue;
        if (speed.doubleValue<=2) {
            if (stop<0) stop=t;
            if (t-stop>=1) armed=t;
            start=-1;
        } else {
            stop=-1;
            if (armed<0 || t-armed>8) continue;
            if (speed.doubleValue<5) { start=-1; continue; }
            if (start<0) start=t;
            if (t-start>=1) return @(start);
        }
    }
    return nil;
}

// Four rings at 0.5 g intervals. The side axis
// is up cross forward (left), while UIKit's x increases to the right.
@interface RallyDial : UIView
@property(nonatomic,strong) UIView *ball;
@end

@implementation RallyDial
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.hidden = YES;
        self.ball = [[UIView alloc] initWithFrame:CGRectMake(44,44,12,12)];
        self.ball.layer.cornerRadius = 6;
        self.ball.layer.borderWidth = 0.8;
        self.ball.layer.borderColor = UIColor.whiteColor.CGColor;
        self.ball.backgroundColor = [UIColor colorWithRed:1 green:0.035 blue:0.06 alpha:1];
        [self addSubview:self.ball];
    }
    return self;
}
- (void)drawRect:(CGRect)rect {
    [[UIColor colorWithWhite:0 alpha:0.72] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:self.bounds] fill];
    [[UIColor colorWithWhite:1 alpha:0.42] setStroke];
    UIBezierPath *grid = [UIBezierPath bezierPath];
    [grid moveToPoint:CGPointMake(12,50)];
    [grid addLineToPoint:CGPointMake(88,50)];
    [grid moveToPoint:CGPointMake(50,12)];
    [grid addLineToPoint:CGPointMake(50,88)];
    for (NSInteger i=1;i<=4;i++) {
        CGFloat r=9*i;
        [grid appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(50-r,50-r,2*r,2*r)]];
    }
    grid.lineWidth=0.8;
    [grid stroke];
    [UIColor.whiteColor setStroke];
    UIBezierPath *axes=[UIBezierPath bezierPath];
    [axes moveToPoint:CGPointMake(14,50)]; [axes addLineToPoint:CGPointMake(86,50)];
    [axes moveToPoint:CGPointMake(50,14)]; [axes addLineToPoint:CGPointMake(50,86)];
    [axes stroke];
    NSDictionary *style = @{NSFontAttributeName:[UIFont boldSystemFontOfSize:9],
                            NSForegroundColorAttributeName:UIColor.whiteColor};
    [@"2G" drawAtPoint:CGPointMake(44,2) withAttributes:style];
    [@"−2" drawAtPoint:CGPointMake(1,44) withAttributes:style];
    [@"2" drawAtPoint:CGPointMake(90,44) withAttributes:style];
    [@"−2" drawAtPoint:CGPointMake(44,87) withAttributes:style];
}
- (void)showForward:(double)f left:(double)l animated:(BOOL)animated {
    double magnitude = hypot(f,l);
    if (!isfinite(magnitude)) { self.hidden = YES; return; }
    CGFloat scale = 36.0 / MAX(2.0, magnitude);
    CGPoint target = CGPointMake(50-l*scale,50-f*scale);

    if (self.hidden || !animated) {
        [self.ball.layer removeAllAnimations];
        self.ball.center = target;
    } else if (!CGPointEqualToPoint(self.ball.center,target)) {
        [UIView animateWithDuration:0.10 delay:0
            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveLinear
            animations:^{ self.ball.center = target; } completion:nil];
    }
    self.hidden = NO;
}
@end

@interface ClipPreview : UIViewController
@property(nonatomic,strong) RallyDial *dial;
@property(nonatomic,copy) NSString *clipID;
@property(nonatomic) double frameRate;
@property(nonatomic,copy) dispatch_block_t openOriginal;
@property(atomic) NSUInteger playbackGeneration;
@property(nonatomic) NSTimeInterval duration;
@property(nonatomic,strong) UISlider *progress;
@property(nonatomic,strong) UILabel *timeLabel;
@property(nonatomic) NSInteger displayedSecond;
@property(nonatomic,strong) UILabel *telemetryLabel;
@property(nonatomic,strong) NSNumber *movementTime;
@property(nonatomic,strong) NSURLSessionDataTask *telemetryTask;
@property(nonatomic,copy) NSArray *telemetry;
@property(nonatomic) NSInteger telemetryTick;
@property(nonatomic) NSTimeInterval shownPosition;
@property(nonatomic,copy) NSArray *pendingBaseline;
@property(nonatomic,copy) NSDictionary *gCalibration;
@property(nonatomic,strong) UIButton *calibrationButton;
@property(nonatomic,strong) UIImageView *picture;
@property(nonatomic,strong) UILabel *message;
@property(nonatomic,strong) UIButton *playbackButton;
@property(nonatomic) BOOL playing;
@property(nonatomic) BOOL reachedEnd;
@property(nonatomic) BOOL frameReady;
@end

@implementation ClipPreview
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Recording preview";
    self.view.backgroundColor = UIColor.blackColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Back to Recordings" style:UIBarButtonItemStylePlain target:self action:@selector(closePreview)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Full video" style:UIBarButtonItemStylePlain target:self action:@selector(fullVideo)];
    self.picture = [UIImageView new];
    self.picture.contentMode = UIViewContentModeScaleAspectFit;
    self.dial = [[RallyDial alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
    [self.picture setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
    self.message = [UILabel new];
    self.message.text = @"Connecting to the camera…";
    self.message.textAlignment = NSTextAlignmentCenter;
    self.message.textColor = UIColor.whiteColor;
    self.message.numberOfLines = 0;
    self.progress = [UISlider new];
    self.progress.maximumValue = self.duration > 0 ? self.duration : 1;
    self.progress.enabled = self.duration > 0;
    self.progress.continuous = NO;
    self.progress.accessibilityLabel = @"Playback position";
    [self.progress addTarget:self action:@selector(seek:) forControlEvents:UIControlEventValueChanged];
    self.timeLabel = [UILabel new];
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.timeLabel.textColor = UIColor.lightGrayColor;
    self.timeLabel.textAlignment = NSTextAlignmentCenter;
    self.telemetryLabel = [UILabel new];
    self.telemetryLabel.text = @"Reading recorded telemetry…";
    self.telemetryLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightSemibold];
    self.telemetryLabel.textColor = UIColor.systemTealColor;
    self.telemetryLabel.textAlignment = NSTextAlignmentCenter;
    self.telemetryLabel.numberOfLines = 0;
    self.telemetryTick = -1;
    self.gCalibration = [NSUserDefaults.standardUserDefaults dictionaryForKey:gCalibrationKey];
    self.calibrationButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.calibrationButton setTitle:@"Calibrate G" forState:UIControlStateNormal];
    [self.calibrationButton addTarget:self action:@selector(calibrateG) forControlEvents:UIControlEventTouchUpInside];
    self.calibrationButton.hidden = YES;
    self.playbackButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.playbackButton addTarget:self action:@selector(togglePlayback) forControlEvents:UIControlEventTouchUpInside];
    [self.playbackButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    UIStackView *layout = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.picture,self.telemetryLabel,self.calibrationButton,self.message,self.progress,self.timeLabel,self.playbackButton
    ]];
    layout.axis = UILayoutConstraintAxisVertical;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:layout];
    [self.view addSubview:self.dial];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [layout.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
        [layout.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [layout.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12]
    ]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(background:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self startAtOffset:0 singleFrame:NO];
    [self loadTelemetry];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self positionDial];
}

- (void)positionDial {
    CGSize imageSize = self.picture.image.size;
    CGRect playerBounds = self.picture.bounds;
    if (CGSizeEqualToSize(imageSize, CGSizeZero) || CGRectIsEmpty(playerBounds)) return;

    CGRect imageRect = AVMakeRectWithAspectRatioInsideRect(imageSize, playerBounds);
    CGRect video = [self.picture convertRect:imageRect toView:self.view];
    CGFloat size = MIN(128, 0.49 * MIN(CGRectGetWidth(video), CGRectGetHeight(video)));
    self.dial.transform = CGAffineTransformMakeScale(size / 100, size / 100);
    self.dial.center = CGPointMake(CGRectGetMinX(video) + 8 + size / 2,
                                   CGRectGetMinY(video) + 8 + size / 2);
}

- (void)loadTelemetry {
    NSString *identifier = [self.clipID stringByAddingPercentEncodingWithAllowedCharacters:
        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
    NSURL *url = endpoint([NSString stringWithFormat:@"videos/%@/sensors", identifier]);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 12;
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    __weak typeof(self) weakSelf = self;
    self.telemetryTask = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error.code == NSURLErrorCancelled) return;
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSArray *samples = (!error && status == 200) ? telemetryFromData(data) : @[@[], @[]];
        dispatch_async(dispatch_get_main_queue(), ^{
            ClipPreview *preview = weakSelf;
            preview.telemetry = samples;
            preview.movementTime = firstMovement(samples[0]);
            preview.telemetryTick = -1;
            [preview showTelemetryAt:preview.shownPosition];
        });
    }];
    [self.telemetryTask resume];
}

- (void)showTelemetryAt:(NSTimeInterval)position {
    self.shownPosition = position;
    if (!self.telemetry) return;
    NSArray *speedSamples = self.telemetry[0], *loadSamples = self.telemetry[1];
    if (!speedSamples.count && !loadSamples.count) {
        self.telemetryLabel.text = @"No recorded speed or G-force available.";
        return;
    }
    NSInteger tick = (NSInteger)(position * 10);
    if (tick == self.telemetryTick) return;
    self.telemetryTick = tick;
    NSNumber *speed = finiteNumber(telemetrySample(speedSamples, position)[@"value"]);
    NSDictionary *sample = telemetrySample(loadSamples, position);

    NSString *speedText = speed ? [NSString stringWithFormat:@"%.0f", speed.doubleValue] : @"—";

    self.calibrationButton.hidden = loadSamples.count == 0;
    self.calibrationButton.enabled = self.frameReady;

    GVector current, baseline, forward, side;
    if (readGVector(sample[@"vector"], &current) &&
        readGVector(self.gCalibration[@"baseline"], &baseline) &&
        readGVector(self.gCalibration[@"forward"], &forward) &&
        readGVector(self.gCalibration[@"side"], &side)) {
        GVector relative = gSubtract(current, baseline);
        double longitudinal = gDot(relative, forward), lateral = gDot(relative, side);


        if (self.frameReady) {
            if (self.dial.hidden) [self positionDial];
            [self.dial showForward:longitudinal left:lateral animated:self.playing];
            self.dial.ball.alpha = 1;
        } else self.dial.hidden = YES;
    } else {
        self.dial.hidden = !self.frameReady || !loadSamples.count;
        if (!self.dial.hidden) {
            [self positionDial];
            [self.dial.ball.layer removeAllAnimations];
            self.dial.ball.center = CGPointMake(50,50);
            self.dial.ball.alpha = 0.35;
        }
    }
    NSString *status = !loadSamples.count ? @"" : !sample ? @"  ·  No G data" :
        self.dial.ball.alpha < 0.5 ? @"  ·  Calibrate G" : @"";
    if (self.movementTime) {
        NSInteger seconds = (NSInteger)floor(self.movementTime.doubleValue);
        status = [status stringByAppendingFormat:@"  ·  Start ≈ %ld:%02ld",(long)(seconds/60),(long)(seconds%60)];
    }
    self.telemetryLabel.text = [NSString stringWithFormat:@"GPS %@ km/h%@", speedText,status];
}

- (void)showCalibrationMessage:(NSString *)message {
    UIAlertController *help = [UIAlertController alertControllerWithTitle:@"G calibration" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [help addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:help animated:YES completion:nil];
}

- (void)calibrateG {
    // Capture the selected frame now, since playback may advance while the dialog is open.
    NSDictionary *sample = telemetrySample(self.telemetry[1], self.shownPosition);
    GVector current;
    if (!readGVector(sample[@"vector"], &current)) {
        [self showCalibrationMessage:@"No accelerometer reading at this point. Move the slider slightly and try again."];
        return;
    }
    if (self.playing) [self togglePlayback];
    if (!self.pendingBaseline) {
        UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Set stationary point"
            message:@"Use a moment when the car is stopped on level ground. Keep the camera in the same mount for both steps."
            preferredStyle:UIAlertControllerStyleAlert];
        [prompt addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [prompt addAction:[UIAlertAction actionWithTitle:@"Use this point" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            ClipPreview *preview = weakSelf;
            preview.pendingBaseline = storeGVector(current);
            [preview.calibrationButton setTitle:@"Set straight acceleration" forState:UIControlStateNormal];
        }]];
        [self presentViewController:prompt animated:YES completion:nil];
        return;
    }
    GVector baseline, forward, side;
    if (!readGVector(self.pendingBaseline, &baseline) || !gAxes(baseline, current, &forward, &side)) {
        [self showCalibrationMessage:@"Choose a moment when the car is clearly accelerating in a straight line on level ground."];
        return;
    }
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Set forward direction"
        message:@"Confirm the car is accelerating straight ahead at this point."
        preferredStyle:UIAlertControllerStyleAlert];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [prompt addAction:[UIAlertAction actionWithTitle:@"Start over" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        ClipPreview *preview = weakSelf;
        preview.pendingBaseline = nil;
        [preview.calibrationButton setTitle:@"Calibrate G" forState:UIControlStateNormal];
    }]];
    [prompt addAction:[UIAlertAction actionWithTitle:@"Save calibration" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        ClipPreview *preview = weakSelf;
        preview.gCalibration = @{@"baseline":storeGVector(baseline), @"forward":storeGVector(forward), @"side":storeGVector(side)};
        [NSUserDefaults.standardUserDefaults setObject:preview.gCalibration forKey:gCalibrationKey];
        preview.pendingBaseline = nil;
        [preview.calibrationButton setTitle:@"Calibrate G" forState:UIControlStateNormal];
        preview.telemetryTick = -1;
        [preview showTelemetryAt:preview.shownPosition];
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.telemetryTask cancel];
    self.playbackGeneration++;
}

- (void)background:(NSNotification *)notification {
    self.playbackGeneration++;
    [self setPlaybackActive:NO];
    self.message.text = @"Paused.";
}

- (void)closePreview {
    self.playbackGeneration++;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)fullVideo {
    self.playbackGeneration++;
    dispatch_block_t original = self.openOriginal;
    [self dismissViewControllerAnimated:YES completion:^{
        dispatch_async(previewQueue(), ^{ dispatch_async(dispatch_get_main_queue(), original); });
    }];
}

- (NSString *)timeString:(NSTimeInterval)seconds {
    NSInteger whole = (NSInteger)MAX(0, seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(whole / 60), (long)(whole % 60)];
}

- (void)showPosition:(NSTimeInterval)seconds {
    if (self.progress.isTracking) return;
    NSTimeInterval position = self.duration > 0 ? MIN(seconds, self.duration) : seconds;
    if (self.duration > 0) self.progress.value = position;
    [self showTelemetryAt:position];
    NSInteger whole = (NSInteger)position;
    if (self.displayedSecond == whole) return;
    self.displayedSecond = whole;
    NSString *elapsed = [self timeString:position];
    self.progress.accessibilityValue = elapsed;
    self.timeLabel.text = self.duration > 0
        ? [NSString stringWithFormat:@"%@ / %@", elapsed, [self timeString:self.duration]]
        : elapsed;
}

- (void)seek:(UISlider *)slider {
    NSTimeInterval lastFrame = MAX(0, self.duration - 1.0 / self.frameRate);
    [self startAtOffset:MIN(slider.value, lastFrame) singleFrame:!self.playing];
}

- (void)setPlaybackActive:(BOOL)playing {
    self.playing = playing;
    if (!playing && self.frameReady) {
        self.telemetryTick = -1;
        [self showTelemetryAt:self.shownPosition];
    }
    [self.playbackButton setTitle:(playing ? @"Pause" : @"Play") forState:UIControlStateNormal];
}

- (void)togglePlayback {
    if (self.playing) {
        self.playbackGeneration++;
        [self setPlaybackActive:NO];
        self.message.text = @"Paused.";
        return;
    }
    [self startAtOffset:(self.reachedEnd ? 0 : self.shownPosition) singleFrame:NO];
}

- (void)startAtOffset:(NSTimeInterval)offset singleFrame:(BOOL)singleFrame {
    [self setPlaybackActive:!singleFrame];
    self.reachedEnd = NO;
    self.frameReady = NO;
    self.dial.hidden = YES;
    self.telemetryTick = -1;
    self.calibrationButton.enabled = NO;
    NSUInteger generation = ++self.playbackGeneration;
    self.displayedSecond = -1;
    [self showPosition:offset];
    self.message.text = offset > 0 ? @"Seeking…" : @"Connecting to the camera…";
    dispatch_async(previewQueue(), ^{ [self receivePreviewAtOffset:offset generation:generation singleFrame:singleFrame]; });
}

- (BOOL)readBytes:(void *)buffer length:(size_t)length socket:(int)socketFD generation:(NSUInteger)generation {
    uint8_t *cursor = buffer;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 8;
    while (length && self.playbackGeneration == generation && NSProcessInfo.processInfo.systemUptime < deadline) {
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

- (NSString *)playFramesFromSocket:(int)socketFD offset:(NSTimeInterval)offset generation:(NSUInteger)generation singleFrame:(BOOL)singleFrame {
    dispatch_queue_t videoQueue = dispatch_queue_create("camera.preview-video", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t audioQueue = dispatch_queue_create("camera.preview-audio", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t videoSlots = dispatch_semaphore_create(45);
    dispatch_semaphore_t audioSlots = dispatch_semaphore_create(90);
    PreviewAudio *audio = [PreviewAudio new];
    NSTimeInterval frameInterval = 1.0 / self.frameRate;
    __block NSTimeInterval nextFrame = 0;
    __block NSUInteger presentedFrames = 0;
    uint32_t firstAudioPTS = 0;
    NSTimeInterval firstAudioTime = 0;
    NSTimeInterval startTime = NSProcessInfo.processInfo.systemUptime + 0.25;
    BOOL receivedVideo = NO;
    BOOL finished = NO;

    while (self.playbackGeneration == generation) {
        @autoreleasepool {
            uint8_t header[20];
            if (![self readBytes:header length:sizeof(header) socket:socketFD generation:generation]) break;
            uint32_t type = previewWord(header + 4);
            uint32_t length = previewWord(header + 8);
            uint32_t pts = previewWord(header + 12);
            if (type == 127) continue;
            if (type == 128) {
                finished = YES;
                break;
            }
            if ((type != 0 && type != 1) || !length || length > 1024 * 1024) break;
            NSMutableData *payload = [NSMutableData dataWithLength:length];
            if (![self readBytes:payload.mutableBytes length:length socket:socketFD generation:generation]) break;

            if (singleFrame) {
                if (type == 1) continue;
                UIImage *frame = [UIImage imageWithData:payload];
                if (!frame) continue;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (self.playbackGeneration == generation) {
                        self.picture.image = frame;
                        self.frameReady = YES;
                        self.telemetryTick = -1;
                        [self showPosition:offset];
                    }
                });
                return @"Paused.";
            }

            dispatch_semaphore_t slots = type == 0 ? videoSlots : audioSlots;
            BOOL acquired = NO;
            while (self.playbackGeneration == generation && !acquired) {
                acquired = dispatch_semaphore_wait(slots, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)) == 0;
            }
            if (self.playbackGeneration != generation) {
                if (acquired) dispatch_semaphore_signal(slots);
                break;
            }

            if (type == 0) {
                receivedVideo = YES;
                dispatch_async(videoQueue, ^{
                    @autoreleasepool {
                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                        if (!nextFrame) nextFrame = MAX(startTime, now);
                        if (nextFrame < now - 0.15) nextFrame = now;
                        UIImage *frame = self.playbackGeneration != generation ? nil : [UIImage imageWithData:payload];
                        if (frame && [self waitForPreviewTime:nextFrame generation:generation]) {
                            NSTimeInterval position = offset + presentedFrames++ * frameInterval;
                            dispatch_sync(dispatch_get_main_queue(), ^{
                                if (self.playbackGeneration == generation) {
                                    self.picture.image = frame;
                                    if (!self.frameReady) self.telemetryTick = -1;
                                    self.frameReady = YES;
                                    [self showPosition:position];
                                    self.message.text = @"Streaming recording";
                                }
                            });
                        }
                        nextFrame += frameInterval;
                        dispatch_semaphore_signal(slots);
                    }
                });
            } else {
                if (!firstAudioTime || pts < firstAudioPTS) {
                    firstAudioPTS = pts;
                    firstAudioTime = MAX(startTime, NSProcessInfo.processInfo.systemUptime);
                }
                NSTimeInterval target = firstAudioTime + (pts - firstAudioPTS) / 90000.0;
                dispatch_async(audioQueue, ^{
                    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                    // Keep malformed timing from stalling a valid audio stream.
                    if (self.playbackGeneration == generation && (target - now > 1.0 || [self waitForPreviewTime:target generation:generation])) [audio enqueue:payload];
                    dispatch_semaphore_signal(slots);
                });
            }
        }
    }
    dispatch_sync(videoQueue, ^{});
    dispatch_sync(audioQueue, ^{ if (finished && self.playbackGeneration == generation) [audio finish]; });
    if (finished && receivedVideo) return @"Preview ended.";
    return @"Preview unavailable. Tap Full video to download and play the recording.";
}

- (BOOL)waitForPreviewTime:(NSTimeInterval)target generation:(NSUInteger)generation {
    while (self.playbackGeneration == generation) {
        NSTimeInterval remaining = target - NSProcessInfo.processInfo.systemUptime;
        if (remaining <= 0) return YES;
        [NSThread sleepForTimeInterval:MIN(0.025, remaining)];
    }
    return NO;
}

- (void)receivePreviewAtOffset:(NSTimeInterval)offset generation:(NSUInteger)generation singleFrame:(BOOL)singleFrame {
    if (self.playbackGeneration != generation) return;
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
        if (port <= 4099 && listen(listener, 1) == 0 && self.playbackGeneration == generation) {
            requested = YES;
            NSMutableDictionary *command = [@{@"id":self.clipID, @"preview_port":@(port), @"preview_active":@YES} mutableCopy];
            if (offset > 0) command[@"offset_secs"] = @(offset);
            if (sendCameraCommand(@"preview", command)) {
                NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 8;
                while (self.playbackGeneration == generation && NSProcessInfo.processInfo.systemUptime < deadline) {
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
                if (connection >= 0) message = [self playFramesFromSocket:connection offset:offset generation:generation singleFrame:singleFrame];
            }
        }
        if (connection >= 0) close(connection);
        close(listener);
    }
    if (requested) {
        sendCameraCommand(@"preview", @{@"id":self.clipID, @"preview_port":@(port), @"preview_active":@NO});
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.playbackGeneration == generation) {
            [self setPlaybackActive:NO];
            self.message.text = message;
            self.reachedEnd = [message isEqualToString:@"Preview ended."];
            if (self.duration > 0 && self.reachedEnd) {
                self.progress.value = self.duration;
                self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@",
                    [self timeString:self.duration], [self timeString:self.duration]];
            }
        }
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
    NSDictionary *clip = self.clips[index.row];
    id duration = clip[@"length_secs"];
    if ([duration isKindOfClass:NSNumber.class]) {
        double seconds = [duration doubleValue];
        if (isfinite(seconds) && seconds > 0) preview.duration = seconds;
    }
    NSNumber *recordedRate = [clip[@"framerate_fps"] isKindOfClass:NSNumber.class] ? clip[@"framerate_fps"] : nil;
    double framesPerSecond = recordedRate.doubleValue ?: 30;
    if ([clip[@"mode"] isEqual:@"slow_motion"]) {
        NSDictionary *slowdown = @{@"1080p":@2, @"720p":@4, @"wvga":@6};
        framesPerSecond /= [slowdown[clip[@"resolution"] ?: @""] doubleValue] ?: 1;
    }
    preview.frameRate = MAX(1, MIN(framesPerSecond, 30));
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
                UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:screen];
                navigation.modalPresentationStyle = UIModalPresentationFullScreen;
                [self presentViewController:navigation animated:YES completion:^{ [screen play]; }];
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
