// DLOutput.mm
//
// DeckLink device discovery and scheduled-playback engine.
//
// Timing: ScreenCaptureKit hands us frames whenever the desktop changes (not on
// a fixed clock). The card needs exactly one frame per frame period. So we keep
// the newest captures and let the card's own completion callback drive
// scheduling: every time a frame finishes, we schedule whatever is newest.
// Static desktop -> the same image repeats. The output clock never drifts
// because it IS the card's clock.
//
// Interlaced: capture runs at the field rate, and each output frame is woven
// from the two most recent captures (older one -> first field in time).
//
// Requires Desktop Video SDK 14.3 or later (IDeckLinkVideoBuffer / IDeckLinkMacOutput).

#import "DLOutput.h"
#include "DeckLinkAPI.h"
#include "DeckLinkAPIVersion.h"   // BLACKMAGIC_DECKLINK_API_VERSION(_STRING): the SDK we build with
#include <CoreFoundation/CFPlugInCOM.h>
#include <Accelerate/Accelerate.h>
#import <Metal/Metal.h>
#import <CoreVideo/CVMetalTextureCache.h>

#include <atomic>
#include <mutex>
#include <cstring>
#include <algorithm>
#include <vector>
#include <memory>
#include <chrono>

NSErrorDomain const DLErrorDomain = @"DeckLinkDisplay";
NSNotificationName const DLDevicesDidChangeNotification = @"DLDevicesDidChangeNotification";

static NSError *DLMakeError(NSString *message, HRESULT hr) {
    NSString *text = hr ? [NSString stringWithFormat:@"%@ (0x%08X)", message, (unsigned)hr] : message;
    return [NSError errorWithDomain:DLErrorDomain
                               code:(NSInteger)hr
                           userInfo:@{NSLocalizedDescriptionKey: text}];
}

static NSString *DLString(CFStringRef s) {
    // DeckLink returns +1 retained CFStrings; hand ownership to ARC.
    return s ? (__bridge_transfer NSString *)s : @"";
}

static bool DLIIDEquals(REFIID a, const REFIID &b) {
    return memcmp(&a, &b, sizeof(REFIID)) == 0;
}

static bool DLIsIUnknown(REFIID iid) {
    CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
    return memcmp(&iid, &iunknown, sizeof(REFIID)) == 0;
}

// MARK: - Devices

@interface DLDevice ()
@property (nonatomic, readwrite) uint64_t deviceID;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite, copy) NSString *modelName;
- (instancetype)initWithDeckLink:(IDeckLink *)deckLink;
- (IDeckLink *)deckLink;
@end

@implementation DLDevice {
    IDeckLink *_deckLink;
}

- (instancetype)initWithDeckLink:(IDeckLink *)deckLink {
    if (!(self = [super init])) return nil;
    _deckLink = deckLink;
    _deckLink->AddRef();

    CFStringRef name = nullptr;
    _deckLink->GetDisplayName(&name);
    _name = DLString(name);

    CFStringRef model = nullptr;
    _deckLink->GetModelName(&model);
    _modelName = DLString(model);

    _deviceID = (uint64_t)(uintptr_t)deckLink;
    IDeckLinkProfileAttributes *attributes = nullptr;
    if (_deckLink->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attributes) == S_OK && attributes) {
        int64_t persistent = 0;
        if (attributes->GetInt(BMDDeckLinkPersistentID, &persistent) == S_OK) {
            _deviceID = (uint64_t)persistent;
        }
        attributes->Release();
    }
    return self;
}

- (void)dealloc {
    if (_deckLink) _deckLink->Release();
}

- (IDeckLink *)deckLink { return _deckLink; }

@end

@interface DLDeviceManager ()
- (void)deckLinkArrived:(IDeckLink *)deckLink;
- (void)deckLinkRemoved:(IDeckLink *)deckLink;
@end

namespace {

class DiscoveryCallback final : public IDeckLinkDeviceNotificationCallback {
public:
    explicit DiscoveryCallback(DLDeviceManager *manager) : manager_(manager), refCount_(1) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (!ppv) return E_INVALIDARG;
        *ppv = nullptr;
        if (DLIsIUnknown(iid) || DLIIDEquals(iid, IID_IDeckLinkDeviceNotificationCallback)) {
            *ppv = static_cast<IDeckLinkDeviceNotificationCallback *>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refCount_; }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG r = --refCount_;
        if (r == 0) delete this;
        return r;
    }

    // Called on a driver thread; hop to main.
    HRESULT STDMETHODCALLTYPE DeckLinkDeviceArrived(IDeckLink *deckLink) override {
        deckLink->AddRef();
        DLDeviceManager *manager = manager_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [manager deckLinkArrived:deckLink];
            deckLink->Release();
        });
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DeckLinkDeviceRemoved(IDeckLink *deckLink) override {
        deckLink->AddRef();
        DLDeviceManager *manager = manager_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [manager deckLinkRemoved:deckLink];
            deckLink->Release();
        });
        return S_OK;
    }

private:
    DLDeviceManager *manager_;   // the shared singleton; lives forever
    std::atomic<ULONG> refCount_;
};

} // namespace

@implementation DLDeviceManager {
    IDeckLinkDiscovery *_discovery;
    DiscoveryCallback *_callback;
    NSMutableArray<DLDevice *> *_devices;
    BOOL _started;
}

+ (DLDeviceManager *)shared {
    static DLDeviceManager *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [DLDeviceManager new]; });
    return instance;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _devices = [NSMutableArray array];
    _driverInstalled = YES;
    return self;
}

- (NSArray<DLDevice *> *)devices { return [_devices copy]; }

- (NSString *)requiredDriverVersion { return @(BLACKMAGIC_DECKLINK_API_VERSION_STRING); }

- (void)start {
    if (_started) return;
    _started = YES;

    // Which Desktop Video is installed, and is it new enough for the SDK we were built with?
    // The version comes back as a number (0xMMmmpp00), the way Blackmagic's own samples read it.
    int64_t version = 0;
    IDeckLinkAPIInformation *info = CreateDeckLinkAPIInformationInstance();
    if (info) {
        if (info->GetInt(BMDDeckLinkAPIVersion, &version) != S_OK) version = 0;
        info->Release();
    }
    if (version > 0) {
        const int major = (int)((version >> 24) & 0xFF);
        const int minor = (int)((version >> 16) & 0xFF);
        const int point = (int)((version >> 8) & 0xFF);
        _installedDriverVersion = point ? [NSString stringWithFormat:@"%d.%d.%d", major, minor, point]
                                        : [NSString stringWithFormat:@"%d.%d", major, minor];
        _driverTooOld = version < (int64_t)BLACKMAGIC_DECKLINK_API_VERSION;
    } else {
        // Fallback: the installed framework's own version.
        NSBundle *framework = [NSBundle bundleWithPath:@"/Library/Frameworks/DeckLinkAPI.framework"];
        NSString *bundleVersion = framework.infoDictionary[@"CFBundleShortVersionString"]
                                  ?: framework.infoDictionary[@"CFBundleVersion"];
        if (bundleVersion.length) _installedDriverVersion = bundleVersion;
    }
    NSLog(@"DLOutput: Desktop Video %@ installed (API 0x%08llX); this build needs %@ or newer%@",
          _installedDriverVersion ?: @"(unknown)", (unsigned long long)version, self.requiredDriverVersion,
          _driverTooOld ? @" (TOO OLD)" : @"");

    _discovery = CreateDeckLinkDiscoveryInstance();
    if (!_discovery) {
        _driverInstalled = NO;
        [[NSNotificationCenter defaultCenter] postNotificationName:DLDevicesDidChangeNotification object:self];
        return;
    }
    _callback = new DiscoveryCallback(self);
    if (_discovery->InstallDeviceNotifications(_callback) != S_OK) {
        _driverInstalled = NO;
        [[NSNotificationCenter defaultCenter] postNotificationName:DLDevicesDidChangeNotification object:self];
    }
}

- (void)deckLinkArrived:(IDeckLink *)deckLink {
    for (DLDevice *d in _devices) if ([d deckLink] == deckLink) return;

    IDeckLinkOutput *output = nullptr;
    if (deckLink->QueryInterface(IID_IDeckLinkOutput, (void **)&output) != S_OK || !output) return;
    output->Release();

    [_devices addObject:[[DLDevice alloc] initWithDeckLink:deckLink]];
    [[NSNotificationCenter defaultCenter] postNotificationName:DLDevicesDidChangeNotification object:self];
}

- (void)deckLinkRemoved:(IDeckLink *)deckLink {
    NSUInteger index = [_devices indexOfObjectPassingTest:^BOOL(DLDevice *d, NSUInteger idx, BOOL *stop) {
        return [d deckLink] == deckLink;
    }];
    if (index == NSNotFound) return;
    [_devices removeObjectAtIndex:index];
    [[NSNotificationCenter defaultCenter] postNotificationName:DLDevicesDidChangeNotification object:self];
}

@end

// MARK: - Modes

@interface DLDisplayMode ()
@property (nonatomic, readwrite) uint32_t modeID;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite) int64_t frameDuration;
@property (nonatomic, readwrite) int64_t timeScale;
@property (nonatomic, readwrite) BOOL interlaced;
@property (nonatomic, readwrite) BOOL upperFieldFirst;
@property (nonatomic, readwrite) BOOL usesYUV;
@property (nonatomic, readwrite) BOOL supports10Bit;
@end

@implementation DLDisplayMode

- (double)framesPerSecond {
    return _frameDuration > 0 ? (double)_timeScale / (double)_frameDuration : 0;
}

- (BOOL)isSD { return _height == 486 || _height == 576 || _height == 480; }

// SD gets a 1024x768 (4:3, square-pixel) virtual display that ScreenCaptureKit scales
// down to the 720-wide raster. macOS won't list a display as small as 648x486 in
// System Settings, and a desktop that short is barely usable anyway. The downscale
// also softens fine horizontal lines, which cuts interlace twitter on SD monitors.
- (NSInteger)displayWidth { return [self isSD] ? 1024 : _width; }
- (NSInteger)displayHeight { return [self isSD] ? 768 : _height; }

- (double)captureRate { return _interlaced ? self.framesPerSecond * 2.0 : self.framesPerSecond; }
- (int64_t)captureFrameDuration { return _frameDuration; }
- (int64_t)captureTimeScale { return _interlaced ? _timeScale * 2 : _timeScale; }

@end

// MARK: - Stats

@interface DLOutputStats ()
@property (nonatomic, readwrite) uint64_t captured, scheduled, repeated, late, dropped;
@property (nonatomic, readwrite, copy) NSString *path;
@property (nonatomic, readwrite) BOOL audioEnabled;
@property (nonatomic, readwrite) uint32_t audioBufferedFrames;
@property (nonatomic, readwrite) uint32_t audioTargetFrames;
@property (nonatomic, readwrite) uint64_t audioDrops, audioPads;
@property (nonatomic, readwrite) double convertAverageMs, convertMaxMs;
@end
@implementation DLOutputStats
@end

// MARK: - 10-bit converter (Metal)

namespace {

// RGB (BGRA8 or 10-bit 'l10r') -> 10-bit 4:2:2 YUV packed as v210:
// 6 pixels in 4 little-endian 32-bit words, three 10-bit values per word.
static const char *kV210ShaderSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct Params {
    uint width;
    uint height;
    uint rowWords;
    uint interlaced;
    uint firstFieldLine;
    uint pad0, pad1, pad2;
    float4 yCoef;
    float4 cbCoef;
    float4 crCoef;
};

static inline uint3 ycbcr10(float3 rgb, constant Params &p) {
    float y  = dot(rgb, p.yCoef.xyz);
    float cb = dot(rgb, p.cbCoef.xyz);
    float cr = dot(rgb, p.crCoef.xyz);
    // 10-bit video range: Y 64-940, Cb/Cr 64-960 around 512.
    return uint3(uint(clamp(rint(64.0 + y * 876.0), 64.0, 940.0)),
                 uint(clamp(rint(512.0 + cb * 896.0), 64.0, 960.0)),
                 uint(clamp(rint(512.0 + cr * 896.0), 64.0, 960.0)));
}

kernel void rgbToV210(texture2d<float, access::read> newer [[texture(0)]],
                      texture2d<float, access::read> older [[texture(1)]],
                      device uint *out                     [[buffer(0)]],
                      constant Params &p                   [[buffer(1)]],
                      uint2 gid                            [[thread_position_in_grid]]) {
    uint x0 = gid.x * 6;
    uint y = gid.y;
    if (y >= p.height || x0 >= p.width) return;

    // Interlaced: first-field lines come from the older capture.
    bool useOlder = p.interlaced != 0 && (y & 1) == p.firstFieldLine;

    float3 rgb[6];
    for (uint i = 0; i < 6; i++) {
        uint2 pos = uint2(min(x0 + i, p.width - 1), y);
        rgb[i] = (useOlder ? older.read(pos) : newer.read(pos)).rgb;
    }

    uint Y[6];
    for (uint i = 0; i < 6; i++) Y[i] = ycbcr10(rgb[i], p).x;
    uint3 c0 = ycbcr10((rgb[0] + rgb[1]) * 0.5, p);   // chroma from each pixel pair
    uint3 c2 = ycbcr10((rgb[2] + rgb[3]) * 0.5, p);
    uint3 c4 = ycbcr10((rgb[4] + rgb[5]) * 0.5, p);

    uint base = y * p.rowWords + gid.x * 4;
    out[base + 0] = c0.y | (Y[0] << 10) | (c0.z << 20);   // Cb0 Y0 Cr0
    out[base + 1] = Y[1] | (c2.y << 10) | (Y[2] << 20);   // Y1 Cb2 Y2
    out[base + 2] = c2.z | (Y[3] << 10) | (c4.y << 20);   // Cr2 Y3 Cb4
    out[base + 3] = Y[4] | (c4.z << 10) | (Y[5] << 20);   // Y4 Cr4 Y5
}
)METAL";

struct V210Params {
    uint32_t width, height, rowWords, interlaced, firstFieldLine, pad0, pad1, pad2;
    float yCoef[4], cbCoef[4], crCoef[4];
};

class V210Converter {
public:
    static int32_t rowBytesFor(int32_t width) { return ((width + 47) / 48) * 128; }

    ~V210Converter() { teardown(); }

    bool setup(int32_t width, int32_t height, bool sd, bool interlaced, int32_t firstFieldLine, NSError **error) {
        teardown();
        device_ = MTLCreateSystemDefaultDevice();
        if (!device_) return fail(error, @"No Metal GPU available for 10-bit conversion");

        static id<MTLComputePipelineState> sharedPipeline;
        static dispatch_once_t once;
        static NSString *pipelineError;
        id<MTLDevice> device = device_;
        dispatch_once(&once, ^{
            NSError *err = nil;
            id<MTLLibrary> library = [device newLibraryWithSource:@(kV210ShaderSource) options:nil error:&err];
            id<MTLFunction> function = [library newFunctionWithName:@"rgbToV210"];
            if (function) sharedPipeline = [device newComputePipelineStateWithFunction:function error:&err];
            if (!sharedPipeline) pipelineError = err.localizedDescription ?: @"unknown error";
        });
        pipeline_ = sharedPipeline;
        if (!pipeline_) return fail(error, [NSString stringWithFormat:@"10-bit shader failed to build: %@", pipelineError]);

        queue_ = [device_ newCommandQueue];
        if (CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device_, nullptr, &cache_) != kCVReturnSuccess) {
            cache_ = nullptr;
            return fail(error, @"Couldn't create a Metal texture cache");
        }

        rowBytes_ = rowBytesFor(width);
        height_ = height;
        out_ = [device_ newBufferWithLength:(NSUInteger)rowBytes_ * (NSUInteger)height
                                    options:MTLResourceStorageModeShared];
        memset(out_.contents, 0, out_.length);

        params_ = {};
        params_.width = (uint32_t)width;
        params_.height = (uint32_t)height;
        params_.rowWords = (uint32_t)(rowBytes_ / 4);
        params_.interlaced = interlaced ? 1 : 0;
        params_.firstFieldLine = (uint32_t)firstFieldLine;
        if (sd) {   // Rec.601
            setCoef(params_.yCoef, 0.299f, 0.587f, 0.114f);
            setCoef(params_.cbCoef, -0.168736f, -0.331264f, 0.5f);
            setCoef(params_.crCoef, 0.5f, -0.418688f, -0.081312f);
        } else {    // Rec.709
            setCoef(params_.yCoef, 0.2126f, 0.7152f, 0.0722f);
            setCoef(params_.cbCoef, -0.114572f, -0.385428f, 0.5f);
            setCoef(params_.crCoef, 0.5f, -0.454153f, -0.045847f);
        }
        return true;
    }

    int32_t rowBytes() const { return rowBytes_; }

    /// Converts into `dst` (rowBytes() * height bytes). Waits for the GPU (~1 ms).
    bool convert(CVPixelBufferRef newer, CVPixelBufferRef older, void *dst) {
        if (!pipeline_ || !queue_ || !cache_ || !out_) return false;
        CVMetalTextureRef newTex = makeTexture(newer);
        CVMetalTextureRef oldTex = (older && older != newer) ? makeTexture(older) : nullptr;
        if (!newTex) { if (oldTex) CFRelease(oldTex); return false; }

        id<MTLTexture> newerTexture = CVMetalTextureGetTexture(newTex);
        id<MTLTexture> olderTexture = oldTex ? CVMetalTextureGetTexture(oldTex) : newerTexture;

        id<MTLCommandBuffer> commands = [queue_ commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline_];
        [encoder setTexture:newerTexture atIndex:0];
        [encoder setTexture:olderTexture atIndex:1];
        [encoder setBuffer:out_ offset:0 atIndex:0];
        [encoder setBytes:&params_ length:sizeof(params_) atIndex:1];

        NSUInteger w = pipeline_.threadExecutionWidth;
        NSUInteger h = std::max<NSUInteger>(1, pipeline_.maxTotalThreadsPerThreadgroup / w);
        MTLSize grid = MTLSizeMake((params_.width + 5) / 6, params_.height, 1);
        [encoder dispatchThreads:grid threadsPerThreadgroup:MTLSizeMake(w, h, 1)];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];

        CFRelease(newTex);
        if (oldTex) CFRelease(oldTex);
        if (commands.status != MTLCommandBufferStatusCompleted) return false;

        memcpy(dst, out_.contents, (size_t)rowBytes_ * (size_t)height_);
        return true;
    }

private:
    static void setCoef(float *c, float r, float g, float b) { c[0] = r; c[1] = g; c[2] = b; c[3] = 0; }

    static bool fail(NSError **error, NSString *message) {
        if (error) *error = DLMakeError(message, 0);
        return false;
    }

    CVMetalTextureRef makeTexture(CVPixelBufferRef pb) {
        MTLPixelFormat format;
        switch (CVPixelBufferGetPixelFormatType(pb)) {
            case kCVPixelFormatType_32BGRA: format = MTLPixelFormatBGRA8Unorm; break;
            case kCVPixelFormatType_ARGB2101010LEPacked: format = MTLPixelFormatBGR10A2Unorm; break;
            default: return nullptr;
        }
        CVMetalTextureRef texture = nullptr;
        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache_, pb, nullptr, format,
                                                      CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb),
                                                      0, &texture) != kCVReturnSuccess) {
            return nullptr;
        }
        return texture;
    }

    void teardown() {
        if (cache_) { CFRelease(cache_); cache_ = nullptr; }
        out_ = nil;
        queue_ = nil;
        pipeline_ = nil;
        device_ = nil;
    }

    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue_ = nil;
    id<MTLComputePipelineState> pipeline_ = nil;
    id<MTLBuffer> out_ = nil;
    CVMetalTextureCacheRef cache_ = nullptr;
    V210Params params_ = {};
    int32_t rowBytes_ = 0;
    int32_t height_ = 0;
};

} // namespace

// MARK: - Playout engine (C++)

namespace {

class Playout;

class OutputCallback final : public IDeckLinkVideoOutputCallback {
public:
    explicit OutputCallback(Playout *owner) : owner_(owner), refCount_(1) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (!ppv) return E_INVALIDARG;
        *ppv = nullptr;
        if (DLIsIUnknown(iid) || DLIIDEquals(iid, IID_IDeckLinkVideoOutputCallback)) {
            *ppv = static_cast<IDeckLinkVideoOutputCallback *>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refCount_; }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG r = --refCount_;
        if (r == 0) delete this;
        return r;
    }

    HRESULT STDMETHODCALLTYPE ScheduledFrameCompleted(IDeckLinkVideoFrame *completedFrame,
                                                      BMDOutputFrameCompletionResult result) override;
    HRESULT STDMETHODCALLTYPE ScheduledPlaybackHasStopped() override { return S_OK; }

private:
    Playout *owner_;
    std::atomic<ULONG> refCount_;
};

class Playout {
public:
    explicit Playout(IDeckLinkOutput *output) : output_(output) { output_->AddRef(); }

    ~Playout() {
        stop();
        output_->Release();
    }

    bool start(DLDisplayMode *mode, bool audio, bool tenBit, NSError **error) {
        if (running_) return true;

        width_ = (int32_t)mode.width;
        height_ = (int32_t)mode.height;
        interlaced_ = mode.interlaced;
        // Upper field = even lines (0, 2, 4...). The first field in time takes the older capture.
        firstFieldLine_ = mode.upperFieldFirst ? 0 : 1;
        tenBit_ = tenBit;
        if (tenBit_) {
            if (!mode.supports10Bit) {
                if (error) *error = DLMakeError([NSString stringWithFormat:@"This card can't output %@ in 10-bit", mode.name], 0);
                return false;
            }
            std::lock_guard<std::mutex> lock(convertMutex_);
            converter_.reset(new V210Converter());
            if (!converter_->setup(width_, height_, height_ <= 576, interlaced_, firstFieldLine_, error)) {
                converter_.reset();
                return false;
            }
            yuv_ = true;
            pixelFormat_ = bmdFormat10BitYUV;
            rowBytes_ = V210Converter::rowBytesFor(width_);
        } else {
            yuv_ = mode.usesYUV;
            pixelFormat_ = yuv_ ? bmdFormat8BitYUV : bmdFormat8BitBGRA;
            rowBytes_ = width_ * (yuv_ ? 2 : 4);
        }
        frameDuration_ = mode.frameDuration;
        timeScale_ = mode.timeScale;
        nextTime_ = 0;
        resetStats();

        if (yuv_ && !tenBit_) {
            const bool sd = (height_ <= 576);
            vImage_YpCbCrPixelRange range = {16, 128, 235, 240, 235, 16, 240, 16};  // 8-bit video range
            vImage_Error err = vImageConvert_ARGBToYpCbCr_GenerateConversion(
                sd ? kvImage_ARGBToYpCbCrMatrix_ITU_R_601_4 : kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2,
                &range, &yuvInfo_, kvImageARGB8888, kvImage422CbYpCrYp8, kvImageNoFlags);
            if (err != kvImageNoError) {
                if (error) *error = DLMakeError(@"Couldn't set up RGB→YUV conversion", (HRESULT)err);
                return false;
            }
        }

        // Zero-copy only works when the card can take the capture as-is: RGB, progressive.
        macOutput_ = nullptr;
        if (!yuv_ && !interlaced_ && !tenBit_) {
            if (output_->QueryInterface(IID_IDeckLinkMacOutput, (void **)&macOutput_) != S_OK) {
                macOutput_ = nullptr;
            }
        }
        zeroCopy_ = (macOutput_ != nullptr);

        HRESULT hr = output_->EnableVideoOutput((BMDDisplayMode)mode.modeID, bmdVideoOutputFlagDefault);
        if (hr != S_OK) {
            if (error) *error = DLMakeError(@"Couldn't enable video output. Is another app using this DeckLink?", hr);
            releaseMacOutput();
            return false;
        }

        black_ = makeBlackFrame();
        if (!black_) {
            if (error) *error = DLMakeError(@"Couldn't allocate a frame on the card", E_FAIL);
            output_->DisableVideoOutput();
            releaseMacOutput();
            return false;
        }

        // Audio must be enabled before scheduled playback starts. Continuous mode:
        // samples play back-to-back in the order we hand them over. A failure here
        // never stops video.
        audioDrops_ = 0;
        audioPads_ = 0;
        if (audio) {
            HRESULT ahr = output_->EnableAudioOutput(bmdAudioSampleRate48kHz,
                                                     bmdAudioSampleType32bitInteger,
                                                     kAudioChannels,
                                                     bmdAudioOutputStreamContinuous);
            std::lock_guard<std::mutex> lock(audioMutex_);
            audioEnabled_ = (ahr == S_OK);
            if (!audioEnabled_) NSLog(@"DLOutput: card refused audio output (0x%08X); video only", (unsigned)ahr);
        }

        callback_ = new OutputCallback(this);
        output_->SetScheduledFrameCompletionCallback(callback_);

        {
            std::lock_guard<std::mutex> lock(scheduleMutex_);
            running_ = true;
            for (int i = 0; i < kPrerollFrames; i++) scheduleNext();
        }

        hr = output_->StartScheduledPlayback(0, timeScale_, 1.0);
        if (hr != S_OK) {
            if (error) *error = DLMakeError(@"Couldn't start scheduled playback", hr);
            stop();
            return false;
        }
        return true;
    }

    void stop() {
        {
            // Wait for any in-flight completion callback to finish scheduling, and make
            // sure no new one starts, before we tear frames down.
            std::lock_guard<std::mutex> lock(scheduleMutex_);
            if (!running_.exchange(false)) return;
        }
        output_->StopScheduledPlayback(0, nullptr, 0);
        output_->SetScheduledFrameCompletionCallback(nullptr);
        {
            std::lock_guard<std::mutex> lock(audioMutex_);
            if (audioEnabled_) {
                audioEnabled_ = false;
                output_->DisableAudioOutput();
            }
        }
        output_->DisableVideoOutput();
        if (callback_) { callback_->Release(); callback_ = nullptr; }
        if (black_) { black_->Release(); black_ = nullptr; }
        releaseMacOutput();
        {
            std::lock_guard<std::mutex> lock(convertMutex_);   // waits for an in-flight conversion
            converter_.reset();
        }
        std::lock_guard<std::mutex> lock(mutex_);
        if (latest_) { CVPixelBufferRelease(latest_); latest_ = nullptr; }
        if (previous_) { CVPixelBufferRelease(previous_); previous_ = nullptr; }
        if (latestFrame_) { latestFrame_->Release(); latestFrame_ = nullptr; }
    }

    bool isRunning() const { return running_; }

    void submit(CVPixelBufferRef pb) {
        if (!running_ || !pb) return;
        CVPixelBufferRef older = nullptr;
        {
            CVPixelBufferRetain(pb);
            std::lock_guard<std::mutex> lock(mutex_);
            if (previous_) CVPixelBufferRelease(previous_);
            previous_ = latest_;
            latest_ = pb;
            captured_++;
            if (!tenBit_) { fresh_ = true; return; }
            if (previous_) older = CVPixelBufferRetain(previous_);
        }

        // 10-bit: convert once per new capture (repeats reuse the result), off the
        // card's callback thread. Captures for one display arrive on one queue, in order.
        IDeckLinkMutableVideoFrame *frame = convert10Bit(pb, older ? older : pb);
        if (older) CVPixelBufferRelease(older);
        if (!frame) return;
        std::lock_guard<std::mutex> lock(mutex_);
        if (latestFrame_) latestFrame_->Release();
        latestFrame_ = frame;
        fresh_ = true;
    }

    // Called on ScreenCaptureKit's audio queue. Keeps the card's audio buffer near
    // kAudioTarget: the Mac's audio clock and the card's video clock drift apart a
    // little, so occasionally a chunk is dropped or a bit of silence is inserted.
    void submitAudio(const int32_t *samples, uint32_t frames) {
        if (!running_ || !samples || frames == 0) return;
        std::lock_guard<std::mutex> lock(audioMutex_);
        if (!audioEnabled_) return;

        uint32_t buffered = 0;
        output_->GetBufferedAudioSampleFrameCount(&buffered);

        const uint32_t target = audioTarget();
        const uint32_t low = target > kAudioWindow + kAudioMinimum ? target - kAudioWindow : kAudioMinimum;
        const uint32_t high = target + kAudioWindow;

        // Steer the buffer back to the target: trim just the excess from the front of
        // this chunk when it's too full, top up with silence when it's running dry.
        uint32_t skip = 0;
        if (buffered > high) {
            skip = std::min(frames, buffered - target);
            audioDrops_++;
        } else if (buffered < low) {
            const uint32_t pad = target - buffered;
            if (silence_.size() < (size_t)pad * kAudioChannels) silence_.assign((size_t)pad * kAudioChannels, 0);
            uint32_t written = 0;
            output_->ScheduleAudioSamples(silence_.data(), pad, 0, 0, &written);
            audioPads_++;
        }
        if (skip >= frames) return;
        uint32_t written = 0;
        output_->ScheduleAudioSamples((void *)(samples + (size_t)skip * kAudioChannels),
                                      frames - skip, 0, 0, &written);
    }

    // Called on the DeckLink callback thread.
    void frameCompleted(BMDOutputFrameCompletionResult result) {
        std::lock_guard<std::mutex> lock(scheduleMutex_);
        if (!running_) return;
        switch (result) {
            case bmdOutputFrameDisplayedLate:
                late_++;
                resyncToCardClock();
                break;
            case bmdOutputFrameDropped:
                dropped_++;
                resyncToCardClock();
                break;
            case bmdOutputFrameFlushed:
                return;
            default:
                break;
        }
        scheduleNext();
    }

    DLOutputStats *stats() const {
        DLOutputStats *s = [DLOutputStats new];
        s.captured = captured_;
        s.scheduled = scheduled_;
        s.repeated = repeated_;
        s.late = late_;
        s.dropped = dropped_;
        NSString *path = tenBit_ ? @"GPU → 10-bit YUV"
                       : zeroCopy_ ? @"Zero-copy" : (yuv_ ? @"RGB→YUV" : @"Copy");
        if (interlaced_) path = [path stringByAppendingString:@" + field weave"];
        s.path = path;

        std::lock_guard<std::mutex> lock(audioMutex_);
        s.audioEnabled = audioEnabled_;
        if (audioEnabled_) {
            uint32_t buffered = 0;
            output_->GetBufferedAudioSampleFrameCount(&buffered);
            s.audioBufferedFrames = buffered;
        }
        s.audioTargetFrames = audioTarget();
        s.audioDrops = audioDrops_;
        s.audioPads = audioPads_;
        s.convertAverageMs = convertAvgMs_.load();
        s.convertMaxMs = convertMaxMs_.load();
        return s;
    }

private:
    static constexpr int kPrerollFrames = 3;   // ~50 ms at 59.94

    // Embedded audio: 48 kHz stereo. Buffer ~50 ms on the card (close to the video
    // delay) plus any user delay, kept within ±30 ms of that target.
    static constexpr uint32_t kAudioChannels = 2;
    static constexpr uint32_t kAudioBase = 2400;      // 50 ms
    static constexpr uint32_t kAudioWindow = 1440;    // ±30 ms
    static constexpr uint32_t kAudioMinimum = 480;    // never let it fall below 10 ms

    uint32_t audioTarget() const {
        const int32_t delay = std::max(0, std::min(1000, audioDelayMs_.load()));
        return kAudioBase + (uint32_t)delay * 48;
    }

    // After a stall (Mac asleep, app hung, driver hiccup) the card's clock has run on
    // ahead of our schedule and every frame would arrive late. Jump the schedule to
    // "now + preroll" on the card's own clock instead of creeping forward a frame at a time.
    void resyncToCardClock() {
        BMDTimeValue streamTime = 0;
        double speed = 0;
        if (output_->GetScheduledStreamTime(timeScale_, &streamTime, &speed) == S_OK && frameDuration_ > 0) {
            BMDTimeValue target = streamTime + kPrerollFrames * frameDuration_;
            target -= target % frameDuration_;   // stay on frame boundaries
            if (nextTime_ < target) nextTime_ = target;
        } else {
            nextTime_ += frameDuration_;
        }
    }

    void scheduleNext() {
        if (!running_) return;

        CVPixelBufferRef newer = nullptr, older = nullptr;
        IDeckLinkVideoFrame *frame = nullptr;
        bool fresh = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (tenBit_) {
                // Already converted at submit time; the same frame may be scheduled repeatedly.
                if (latestFrame_) { frame = latestFrame_; frame->AddRef(); }
            } else {
                if (latest_) newer = CVPixelBufferRetain(latest_);
                if (previous_) older = CVPixelBufferRetain(previous_);
            }
            fresh = fresh_;
            fresh_ = false;
        }
        if (frame && !fresh) repeated_++;

        if (newer) {
            frame = frameFromCaptures(newer, older ? older : newer);
            if (!fresh) repeated_++;
        }
        if (newer) CVPixelBufferRelease(newer);
        if (older) CVPixelBufferRelease(older);

        if (!frame) {
            frame = black_;
            frame->AddRef();
        }

        if (output_->ScheduleVideoFrame(frame, nextTime_, frameDuration_, timeScale_) == S_OK) {
            scheduled_++;
        }
        frame->Release();
        nextTime_ += frameDuration_;
    }

    bool matchesRaster(CVPixelBufferRef pb) const {
        const OSType format = CVPixelBufferGetPixelFormatType(pb);
        return (int32_t)CVPixelBufferGetWidth(pb) == width_ &&
               (int32_t)CVPixelBufferGetHeight(pb) == height_ &&
               (format == kCVPixelFormatType_32BGRA ||
                (tenBit_ && format == kCVPixelFormatType_ARGB2101010LEPacked));
    }

    IDeckLinkMutableVideoFrame *convert10Bit(CVPixelBufferRef newer, CVPixelBufferRef older) {
        if (!matchesRaster(newer)) return nullptr;
        if (!matchesRaster(older)) older = newer;

        std::lock_guard<std::mutex> lock(convertMutex_);
        if (!running_ || !converter_) return nullptr;

        IDeckLinkMutableVideoFrame *frame = nullptr;
        if (output_->CreateVideoFrame(width_, height_, rowBytes_, bmdFormat10BitYUV,
                                      bmdFrameFlagDefault, &frame) != S_OK) {
            return nullptr;
        }
        IDeckLinkVideoBuffer *buffer = nullptr;
        bool ok = false;
        if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, (void **)&buffer) == S_OK) {
            if (buffer->StartAccess(bmdBufferAccessWrite) == S_OK) {
                void *dst = nullptr;
                if (buffer->GetBytes(&dst) == S_OK && dst) {
                    const auto t0 = std::chrono::steady_clock::now();
                    ok = converter_->convert(newer, older, dst);
                    const double ms = std::chrono::duration<double, std::milli>(
                        std::chrono::steady_clock::now() - t0).count();
                    // Smoothed average, plus the worst case since this output started.
                    const double avg = convertAvgMs_.load();
                    convertAvgMs_.store(avg == 0 ? ms : avg * 0.95 + ms * 0.05);
                    if (ms > convertMaxMs_.load()) convertMaxMs_.store(ms);
                }
                buffer->EndAccess(bmdBufferAccessWrite);
            }
            buffer->Release();
        }
        if (!ok) { frame->Release(); return nullptr; }
        return frame;
    }

    IDeckLinkVideoFrame *frameFromCaptures(CVPixelBufferRef newer, CVPixelBufferRef older) {
        if (!matchesRaster(newer)) return nullptr;     // wrong shape; show black rather than garbage
        if (!matchesRaster(older)) older = newer;

        if (zeroCopy_ && macOutput_) {
            IDeckLinkMutableVideoFrame *wrapped = nullptr;
            if (macOutput_->CreateVideoFrameFromCVPixelBufferRef((void *)newer, &wrapped) == S_OK && wrapped) {
                return wrapped;
            }
            zeroCopy_ = false;  // driver/device doesn't like it; fall back to copying for good
        }

        IDeckLinkMutableVideoFrame *frame = nullptr;
        if (output_->CreateVideoFrame(width_, height_, rowBytes_, pixelFormat_,
                                      bmdFrameFlagDefault, &frame) != S_OK) {
            return nullptr;
        }
        IDeckLinkVideoBuffer *buffer = nullptr;
        if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, (void **)&buffer) != S_OK) {
            frame->Release();
            return nullptr;
        }

        bool ok = false;
        if (buffer->StartAccess(bmdBufferAccessWrite) == S_OK) {
            void *dst = nullptr;
            if (buffer->GetBytes(&dst) == S_OK && dst) {
                ok = fill((uint8_t *)dst, newer, older);
            }
            buffer->EndAccess(bmdBufferAccessWrite);
        }
        buffer->Release();

        if (!ok) { frame->Release(); return nullptr; }
        return frame;
    }

    // Writes one output frame. Progressive: all lines from `newer`.
    // Interlaced: first-field lines from `older`, second-field lines from `newer`.
    bool fill(uint8_t *dst, CVPixelBufferRef newer, CVPixelBufferRef older) {
        if (CVPixelBufferLockBaseAddress(newer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return false;
        if (CVPixelBufferLockBaseAddress(older, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            CVPixelBufferUnlockBaseAddress(newer, kCVPixelBufferLock_ReadOnly);
            return false;
        }
        const uint8_t *srcNew = (const uint8_t *)CVPixelBufferGetBaseAddress(newer);
        const uint8_t *srcOld = (const uint8_t *)CVPixelBufferGetBaseAddress(older);
        const size_t strideNew = CVPixelBufferGetBytesPerRow(newer);
        const size_t strideOld = CVPixelBufferGetBytesPerRow(older);

        bool ok = true;
        if (!interlaced_) {
            ok = writeLines(dst, srcNew, strideNew, 0, 1);
        } else {
            const int32_t first = firstFieldLine_;
            ok = writeLines(dst, srcOld, strideOld, first, 2) &&
                 writeLines(dst, srcNew, strideNew, 1 - first, 2);
        }

        CVPixelBufferUnlockBaseAddress(older, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(newer, kCVPixelBufferLock_ReadOnly);
        return ok;
    }

    // Copies/converts lines startLine, startLine+step, ... from src into the same lines of dst.
    bool writeLines(uint8_t *dst, const uint8_t *src, size_t srcStride, int32_t startLine, int32_t step) {
        if (!src || startLine >= height_) return true;
        const vImagePixelCount lines = (vImagePixelCount)((height_ - startLine + step - 1) / step);

        if (!yuv_) {
            const size_t copyBytes = std::min(srcStride, (size_t)rowBytes_);
            for (int32_t y = startLine; y < height_; y += step) {
                memcpy(dst + (size_t)y * rowBytes_, src + (size_t)y * srcStride, copyBytes);
            }
            return true;
        }

        // Striding by `step` rows lets vImage convert just one field in place.
        vImage_Buffer in;
        in.data = (void *)(src + (size_t)startLine * srcStride);
        in.height = lines;
        in.width = (vImagePixelCount)width_;
        in.rowBytes = srcStride * (size_t)step;

        vImage_Buffer out;
        out.data = dst + (size_t)startLine * rowBytes_;
        out.height = lines;
        out.width = (vImagePixelCount)width_;
        out.rowBytes = (size_t)rowBytes_ * (size_t)step;

        const uint8_t bgraToArgb[4] = {3, 2, 1, 0};
        return vImageConvert_ARGB8888To422CbYpCrYp8(&in, &out, &yuvInfo_, bgraToArgb, kvImageNoFlags) == kvImageNoError;
    }

    IDeckLinkMutableVideoFrame *makeBlackFrame() {
        IDeckLinkMutableVideoFrame *frame = nullptr;
        if (output_->CreateVideoFrame(width_, height_, rowBytes_, pixelFormat_,
                                      bmdFrameFlagDefault, &frame) != S_OK) {
            return nullptr;
        }
        IDeckLinkVideoBuffer *buffer = nullptr;
        if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, (void **)&buffer) == S_OK) {
            if (buffer->StartAccess(bmdBufferAccessWrite) == S_OK) {
                void *dst = nullptr;
                if (buffer->GetBytes(&dst) == S_OK && dst) {
                    const size_t total = (size_t)rowBytes_ * (size_t)height_;
                    if (tenBit_) {
                        // v210 black: Y 64, Cb/Cr 512. The word pattern repeats every two words.
                        const uint32_t a = 512u | (64u << 10) | (512u << 20);
                        const uint32_t b = 64u | (512u << 10) | (64u << 20);
                        uint32_t *w = (uint32_t *)dst;
                        for (size_t i = 0; i < total / 4; i++) w[i] = (i & 1) ? b : a;
                    } else if (yuv_) {
                        // 2vuy black: Cb 128, Y 16, Cr 128, Y 16
                        uint8_t *p = (uint8_t *)dst;
                        for (size_t i = 0; i + 3 < total; i += 4) {
                            p[i] = 128; p[i + 1] = 16; p[i + 2] = 128; p[i + 3] = 16;
                        }
                    } else {
                        memset(dst, 0, total);
                    }
                }
                buffer->EndAccess(bmdBufferAccessWrite);
            }
            buffer->Release();
        }
        return frame;
    }

    void releaseMacOutput() {
        if (macOutput_) { macOutput_->Release(); macOutput_ = nullptr; }
    }

    void resetStats() {
        captured_ = scheduled_ = repeated_ = late_ = dropped_ = 0;
        convertAvgMs_ = 0;
        convertMaxMs_ = 0;
    }

    IDeckLinkOutput *output_ = nullptr;
    IDeckLinkMacOutput *macOutput_ = nullptr;
    OutputCallback *callback_ = nullptr;
    IDeckLinkMutableVideoFrame *black_ = nullptr;

    std::mutex scheduleMutex_;            // serialises scheduling against stop()
    std::mutex convertMutex_;             // guards converter_ (10-bit)
    std::unique_ptr<V210Converter> converter_;
    IDeckLinkMutableVideoFrame *latestFrame_ = nullptr;   // 10-bit: newest converted frame, guarded by mutex_
    bool tenBit_ = false;
    mutable std::mutex audioMutex_;       // guards audioEnabled_ and audio scheduling
    bool audioEnabled_ = false;           // guarded by audioMutex_
    std::vector<int32_t> silence_;        // guarded by audioMutex_
    std::atomic<uint64_t> audioDrops_{0}, audioPads_{0};

public:
    std::atomic<int32_t> audioDelayMs_{0};
private:
    std::mutex mutex_;
    CVPixelBufferRef latest_ = nullptr;   // guarded by mutex_
    CVPixelBufferRef previous_ = nullptr; // guarded by mutex_
    bool fresh_ = false;                  // guarded by mutex_

    std::atomic<bool> running_{false};
    std::atomic<bool> zeroCopy_{false};

    int32_t width_ = 0, height_ = 0, rowBytes_ = 0;
    BMDPixelFormat pixelFormat_ = bmdFormat8BitBGRA;
    bool yuv_ = false;
    bool interlaced_ = false;
    int32_t firstFieldLine_ = 0;
    vImage_ARGBToYpCbCr yuvInfo_ = {};

    BMDTimeValue frameDuration_ = 0;
    BMDTimeScale timeScale_ = 0;
    BMDTimeValue nextTime_ = 0;  // only touched under scheduleMutex_

    std::atomic<uint64_t> captured_{0}, scheduled_{0}, repeated_{0}, late_{0}, dropped_{0};
    std::atomic<double> convertAvgMs_{0}, convertMaxMs_{0};
};

HRESULT OutputCallback::ScheduledFrameCompleted(IDeckLinkVideoFrame *, BMDOutputFrameCompletionResult result) {
    owner_->frameCompleted(result);
    return S_OK;
}

} // namespace

// MARK: - Reference

@interface DLReferenceStatus ()
@property (nonatomic, readwrite) BOOL hasReferenceInput;
@property (nonatomic, readwrite) BOOL signalPresent;
@property (nonatomic, readwrite) BOOL outputLocked;
@property (nonatomic, readwrite, copy, nullable) NSString *signalName;
@end
@implementation DLReferenceStatus
@end

// MARK: - DLOutput

@implementation DLOutput {
    IDeckLinkOutput *_output;
    IDeckLinkStatus *_status;          // optional; reference signal detection
    BOOL _hasReferenceInput;
    Playout *_playout;
    NSArray<DLDisplayMode *> *_supportedModes;
}

- (nullable instancetype)initWithDevice:(DLDevice *)device error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _device = device;

    if ([device deckLink]->QueryInterface(IID_IDeckLinkOutput, (void **)&_output) != S_OK || !_output) {
        if (error) *error = DLMakeError(@"This DeckLink device has no output", 0);
        return nil;
    }

    _playout = new Playout(_output);
    _supportedModes = [self enumerateModes];

    _hasReferenceInput = NO;
    IDeckLinkProfileAttributes *attributes = nullptr;
    if ([device deckLink]->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attributes) == S_OK && attributes) {
        bool hasRef = false;
        if (attributes->GetFlag(BMDDeckLinkHasReferenceInput, &hasRef) == S_OK) _hasReferenceInput = hasRef;
        attributes->Release();
    }
    if ([device deckLink]->QueryInterface(IID_IDeckLinkStatus, (void **)&_status) != S_OK) _status = nullptr;
    return self;
}

- (void)dealloc {
    delete _playout;   // stops playback
    if (_status) _status->Release();
    if (_output) _output->Release();
}

- (DLReferenceStatus *)currentReference {
    DLReferenceStatus *ref = [DLReferenceStatus new];
    ref.hasReferenceInput = _hasReferenceInput;
    if (!_hasReferenceInput) return ref;

    if (_status) {
        bool locked = false;
        if (_status->GetFlag(bmdDeckLinkStatusReferenceSignalLocked, &locked) == S_OK) ref.signalPresent = locked;
        int64_t mode = 0;
        if (locked && _status->GetInt(bmdDeckLinkStatusReferenceSignalMode, &mode) == S_OK && mode != 0) {
            ref.signalName = [self nameForMode:(BMDDisplayMode)mode];
        }
    }

    if (_playout->isRunning()) {
        BMDReferenceStatus status = 0;
        if (_output->GetReferenceStatus(&status) == S_OK) {
            if (status & bmdReferenceNotSupportedByHardware) {
                ref.hasReferenceInput = NO;
            } else {
                ref.outputLocked = (status & bmdReferenceLocked) != 0;
            }
        }
    }
    return ref;
}

/// Friendly name for a BMDDisplayMode, falling back to its FourCC (e.g. 'Hi59').
- (NSString *)nameForMode:(BMDDisplayMode)mode {
    for (DLDisplayMode *m in _supportedModes) {
        if (m.modeID == (uint32_t)mode) return m.name;
    }
    char fourcc[5] = {(char)((mode >> 24) & 0xFF), (char)((mode >> 16) & 0xFF),
                      (char)((mode >> 8) & 0xFF), (char)(mode & 0xFF), 0};
    return [NSString stringWithFormat:@"'%s'", fourcc];
}

- (bool)supportsMode:(BMDDisplayMode)mode pixelFormat:(BMDPixelFormat)format {
    bool supported = false;
    BMDDisplayMode actual = 0;
    HRESULT hr = _output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, mode, format,
                                               bmdNoVideoOutputConversion, bmdSupportedVideoModeDefault,
                                               &actual, &supported);
    return hr == S_OK && supported;
}

- (NSArray<DLDisplayMode *> *)enumerateModes {
    NSMutableArray<DLDisplayMode *> *modes = [NSMutableArray array];
    IDeckLinkDisplayModeIterator *iterator = nullptr;
    if (_output->GetDisplayModeIterator(&iterator) != S_OK || !iterator) return modes;

    IDeckLinkDisplayMode *mode = nullptr;
    while (iterator->Next(&mode) == S_OK) {
        const BMDDisplayMode modeID = mode->GetDisplayMode();
        const bool rgb = [self supportsMode:modeID pixelFormat:bmdFormat8BitBGRA];
        const bool yuv = !rgb && [self supportsMode:modeID pixelFormat:bmdFormat8BitYUV];

        if (rgb || yuv) {
            BMDTimeValue duration = 0;
            BMDTimeScale scale = 0;
            mode->GetFrameRate(&duration, &scale);
            CFStringRef name = nullptr;
            mode->GetName(&name);
            const BMDFieldDominance field = mode->GetFieldDominance();

            DLDisplayMode *m = [DLDisplayMode new];
            m.modeID = (uint32_t)modeID;
            m.name = DLString(name);
            m.width = mode->GetWidth();
            m.height = mode->GetHeight();
            m.frameDuration = duration;
            m.timeScale = scale;
            m.interlaced = (field == bmdLowerFieldFirst || field == bmdUpperFieldFirst);
            m.upperFieldFirst = (field == bmdUpperFieldFirst);
            m.usesYUV = yuv;
            m.supports10Bit = [self supportsMode:modeID pixelFormat:bmdFormat10BitYUV];
            if (duration > 0 && scale > 0 && m.width > 0 && m.height > 0) {
                [modes addObject:m];
            }
        }
        mode->Release();
    }
    iterator->Release();
    return modes;
}

- (NSArray<DLDisplayMode *> *)supportedModes { return _supportedModes; }
- (BOOL)isRunning { return _playout->isRunning(); }
- (DLOutputStats *)currentStats { return _playout->stats(); }

- (BOOL)startWithMode:(DLDisplayMode *)mode audio:(BOOL)audio tenBit:(BOOL)tenBit error:(NSError **)error {
    return _playout->start(mode, audio, tenBit, error) ? YES : NO;
}

- (int32_t)audioDelayMs { return _playout->audioDelayMs_.load(); }
- (void)setAudioDelayMs:(int32_t)ms { _playout->audioDelayMs_.store(std::max(0, std::min(1000, ms))); }

- (void)submitAudioSamples:(const int32_t *)samples frameCount:(uint32_t)frameCount {
    _playout->submitAudio(samples, frameCount);
}

- (void)submitPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    _playout->submit(pixelBuffer);
}

- (void)stop {
    _playout->stop();
}

@end
