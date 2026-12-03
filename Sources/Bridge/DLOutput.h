// DLOutput.h
//
// Objective-C face of the DeckLink side of the app. Pure Objective-C so Swift
// can import it; all the C++ / COM work lives in DLOutput.mm.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const DLErrorDomain;

/// Posted on the main thread whenever a DeckLink device is plugged in or removed.
extern NSNotificationName const DLDevicesDidChangeNotification;

// MARK: - Devices

/// One DeckLink sub-device that can output video (e.g. one SDI connector on a Duo 2).
@interface DLDevice : NSObject
/// Stable across launches when the driver provides a persistent ID.
@property (nonatomic, readonly) uint64_t deviceID;
@property (nonatomic, readonly, copy) NSString *name;        // "DeckLink Duo (1)"
@property (nonatomic, readonly, copy) NSString *modelName;   // "DeckLink Duo 2"
@end

/// Watches for DeckLink hardware arriving and leaving (Thunderbolt hot-plug included).
@interface DLDeviceManager : NSObject
@property (class, nonatomic, readonly) DLDeviceManager *shared;
/// Main thread only. Devices that have a video output, in arrival order.
@property (nonatomic, readonly) NSArray<DLDevice *> *devices;
/// NO if Blackmagic Desktop Video isn't installed.
@property (nonatomic, readonly) BOOL driverInstalled;
/// Installed Desktop Video version, e.g. "16.6". nil if not installed or unknown.
@property (nonatomic, readonly, copy, nullable) NSString *installedDriverVersion;
/// Oldest Desktop Video this build works with: the version of the SDK headers it was
/// built with, e.g. "14.3". Newer drivers support older SDKs, not the other way round.
@property (nonatomic, readonly, copy) NSString *requiredDriverVersion;
/// YES when the installed Desktop Video is older than requiredDriverVersion. Cards are then
/// found but their outputs can't be opened, so they don't appear.
@property (nonatomic, readonly) BOOL driverTooOld;
/// Starts discovery. Existing devices arrive (asynchronously) right after.
- (void)start;
@end

// MARK: - Modes

/// An output mode the device supports, with everything needed to build the
/// matching virtual display and capture.
@interface DLDisplayMode : NSObject
@property (nonatomic, readonly) uint32_t modeID;          // BMDDisplayMode
@property (nonatomic, readonly, copy) NSString *name;     // "1080i59.94", "NTSC", "2160p25"
@property (nonatomic, readonly) NSInteger width;          // signal raster, e.g. 720
@property (nonatomic, readonly) NSInteger height;         //                e.g. 486
@property (nonatomic, readonly) int64_t frameDuration;    // e.g. 1001
@property (nonatomic, readonly) int64_t timeScale;        // e.g. 30000
@property (nonatomic, readonly) double framesPerSecond;

@property (nonatomic, readonly) BOOL interlaced;
@property (nonatomic, readonly) BOOL upperFieldFirst;     // only meaningful when interlaced
@property (nonatomic, readonly) BOOL usesYUV;             // card won't take RGB in this mode
@property (nonatomic, readonly) BOOL supports10Bit;       // card can take 10-bit YUV (v210) in this mode

/// Size of the virtual display. Same as width/height except SD, where pixels
/// aren't square: both NTSC and PAL use a 1024x768 (4:3) display, scaled to the raster.
@property (nonatomic, readonly) NSInteger displayWidth;
@property (nonatomic, readonly) NSInteger displayHeight;

/// How often to capture: the field rate for interlaced modes, else the frame rate.
@property (nonatomic, readonly) double captureRate;
@property (nonatomic, readonly) int64_t captureFrameDuration;
@property (nonatomic, readonly) int64_t captureTimeScale;
@end

// MARK: - Output

@interface DLOutputStats : NSObject
@property (nonatomic, readonly) uint64_t captured;   // frames handed in from ScreenCaptureKit
@property (nonatomic, readonly) uint64_t scheduled;  // frames sent to the card
@property (nonatomic, readonly) uint64_t repeated;   // scheduled frames that re-used the previous image
@property (nonatomic, readonly) uint64_t late;
@property (nonatomic, readonly) uint64_t dropped;
@property (nonatomic, readonly, copy) NSString *path; // "Zero-copy", "RGB→YUV + field weave", ...

// Embedded audio (48 kHz stereo). Zero when audio is off.
@property (nonatomic, readonly) BOOL audioEnabled;
@property (nonatomic, readonly) uint32_t audioBufferedFrames;  // on the card, waiting to play
@property (nonatomic, readonly) uint32_t audioTargetFrames;    // where the buffer is steered (base + delay)
@property (nonatomic, readonly) uint64_t audioDrops;           // chunks dropped (buffer too full: clock drift)
@property (nonatomic, readonly) uint64_t audioPads;            // silence inserts (buffer ran low)

// 10-bit GPU conversion time per frame, in milliseconds (0 when not in 10-bit).
@property (nonatomic, readonly) double convertAverageMs;
@property (nonatomic, readonly) double convertMaxMs;
@end

/// Genlock state for one output. Reference input is shared by all outputs on a card.
@interface DLReferenceStatus : NSObject
/// NO for cards with no reference input (everything else is then meaningless).
@property (nonatomic, readonly) BOOL hasReferenceInput;
/// A valid reference signal is detected on the input.
@property (nonatomic, readonly) BOOL signalPresent;
/// The output is genlocked to it. Only meaningful while the output is running.
@property (nonatomic, readonly) BOOL outputLocked;
/// Detected reference format, e.g. "1080i59.94" or "NTSC" (blackburst). nil if none.
@property (nonatomic, readonly, copy, nullable) NSString *signalName;
@end

@interface DLOutput : NSObject

- (nullable instancetype)initWithDevice:(DLDevice *)device
                                  error:(NSError **)error NS_SWIFT_NAME(init(device:));
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) DLDevice *device;

/// Every mode this device can output, in the driver's order.
@property (nonatomic, readonly) NSArray<DLDisplayMode *> *supportedModes;

@property (nonatomic, readonly) BOOL isRunning;

/// Extra audio delay in milliseconds (0–1000), on top of the ~50 ms base buffer.
/// Thread-safe; takes effect within a fraction of a second, no restart needed.
@property (atomic) int32_t audioDelayMs;
@property (nonatomic, readonly) DLOutputStats *currentStats;
/// Cheap enough to poll a couple of times a second. Works whether or not the output is running.
@property (nonatomic, readonly) DLReferenceStatus *currentReference;

/// Enables output and starts scheduled playback (black until frames arrive).
/// With `audio`, also enables 48 kHz stereo embedded audio. If the card refuses
/// audio, video still starts and `currentStats.audioEnabled` stays NO.
/// With `tenBit`, frames are converted on the GPU to 10-bit YUV (v210); input may be
/// 32BGRA or ARGB2101010 ('l10r'). Requires `mode.supports10Bit`.
- (BOOL)startWithMode:(DLDisplayMode *)mode
                audio:(BOOL)audio
               tenBit:(BOOL)tenBit
                error:(NSError **)error NS_SWIFT_NAME(start(mode:audio:tenBit:));

/// Thread-safe. Hands in the newest capture; the card's clock decides when it's shown.
/// Expects a buffer at the mode's width x height: 32BGRA, or 'l10r' in 10-bit mode.
- (void)submitPixelBuffer:(CVPixelBufferRef)pixelBuffer NS_SWIFT_NAME(submit(_:));

/// Thread-safe. Interleaved stereo, 32-bit signed integer, 48 kHz.
/// Ignored unless the output was started with audio.
- (void)submitAudioSamples:(const int32_t *)samples
                frameCount:(uint32_t)frameCount NS_SWIFT_NAME(submitAudio(_:frameCount:));

- (void)stop;

@end

NS_ASSUME_NONNULL_END
