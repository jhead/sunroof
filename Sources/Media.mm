#import "Media.h"
#import <AudioToolbox/AudioToolbox.h>
#include <opus/opus_multistream.h>
#include <atomic>
#include <mutex>
#include <vector>

// The transport can split a NAL across UDP packets, so find start codes only
// after joining the fragments. Apple expects a four-byte size before each NAL.
struct StartCode { size_t offset, size; };
static StartCode nextStart(const uint8_t *p, size_t from, size_t size) {
    for (size_t i = from; i + 2 < size; ++i) {
        if (p[i] || p[i+1]) continue;
        if (p[i+2] == 1) return {i, 3};
        if (i + 3 < size && !p[i+2] && p[i+3] == 1) return {i, 4};
    }
    return {size, 0};
}

@implementation SRMedia {
    CMVideoFormatDescriptionRef _format;
    std::vector<uint8_t> _annex, _avcc;
    AudioQueueRef _queue;
    OpusMSDecoder *_opus;
    AudioQueueBufferRef _free[8];
    std::mutex _audioLock;
    size_t _available;
    int _samples, _channels;
    BOOL _started;
    std::atomic_ulong _frames, _audioPackets;
}
- (instancetype)init {
    if ((self = [super init])) {
        _display = [AVSampleBufferDisplayLayer layer];
        _display.videoGravity = AVLayerVideoGravityResizeAspect;
        _display.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    }
    return self;
}
- (unsigned long)frames { return _frames.load(); }
- (unsigned long)audioPackets { return _audioPackets.load(); }
- (int)submit:(PDECODE_UNIT)unit {
    AVSampleBufferVideoRenderer *renderer = _display.sampleBufferRenderer;
    if (renderer.requiresFlushToResumeDecoding || renderer.status == AVQueuedSampleBufferRenderingStatusFailed || !renderer.readyForMoreMediaData) {
        [renderer flush];
        if (unit->frameType != FRAME_TYPE_IDR) return DR_NEED_IDR;
    }
    _annex.clear(); _annex.reserve(unit->fullLength);
    for (PLENTRY entry = unit->bufferList; entry; entry = entry->next) {
        const uint8_t *p = (uint8_t *)entry->data;
        _annex.insert(_annex.end(), p, p + entry->length);
    }
    const uint8_t *p = _annex.data();
    const uint8_t *params[2] = {};
    size_t sizes[2] = {};
    _avcc.clear();
    for (StartCode start = nextStart(p, 0, _annex.size()); start.size;) {
        size_t begin = start.offset + start.size;
        start = nextStart(p, begin, _annex.size());
        size_t len = start.offset - begin;
        if (!len) continue;
        int type = p[begin] & 31;
        if (type == 7 || type == 8) {
            params[type-7] = p + begin;
            sizes[type-7] = len;
        } else {
            uint32_t length = htonl((uint32_t)len);
            const auto *bytes = (const uint8_t *)&length;
            _avcc.insert(_avcc.end(), bytes, bytes + sizeof(length));
            _avcc.insert(_avcc.end(), p + begin, p + begin + len);
        }
    }
    if (params[0] && params[1]) {
        CMVideoFormatDescriptionRef format = nullptr;
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, 2, params, sizes, 4, &format)) return DR_NEED_IDR;
        if (_format) CFRelease(_format);
        _format = format;
    }
    if (!_format || _avcc.empty()) return DR_NEED_IDR;

    size_t size = _avcc.size();
    CMBlockBufferRef block = nullptr;
    // A contiguous owned block allows CoreMedia to retain the bytes until decode finishes.
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, size, nullptr, nullptr, 0, size, 0, &block)) return DR_NEED_IDR;
    OSStatus status = CMBlockBufferReplaceDataBytes(_avcc.data(), block, 0, size);
    CMSampleTimingInfo time = {kCMTimeInvalid, CMTimeMake(unit->presentationTimeUs, 1000000), kCMTimeInvalid};
    CMSampleBufferRef sample = nullptr;
    if (!status) status = CMSampleBufferCreateReady(nullptr, block, _format, 1, 1, &time, 1, &size, &sample);
    CFRelease(block);
    if (status) return DR_NEED_IDR;
    CFArrayRef flags = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    auto dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(flags, 0);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    if (unit->frameType != FRAME_TYPE_IDR) CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
    [renderer enqueueSampleBuffer:sample];
    CFRelease(sample);
    if (_frames.fetch_add(1) == 0 && self.firstFrame) {
        CGSize dimensions = CMVideoFormatDescriptionGetPresentationDimensions(_format, true, true);
        self.firstFrame(dimensions);
    }
    return DR_OK;
}
- (void)returnBuffer:(AudioQueueBufferRef)buffer {
    std::lock_guard<std::mutex> guard(_audioLock);
    _free[_available++] = buffer;
}
static void audioReturned(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    [(__bridge SRMedia *)context returnBuffer:buffer];
}
- (int)openAudio:(POPUS_MULTISTREAM_CONFIGURATION)config {
    _samples = config->samplesPerFrame;
    _channels = config->channelCount;
    int error = 0;
    _opus = opus_multistream_decoder_create(config->sampleRate, _channels, config->streams,
                                             config->coupledStreams, config->mapping, &error);
    if (!_opus) return -1;
    UInt32 bytes = (UInt32)(_channels * sizeof(opus_int16));
    AudioStreamBasicDescription fmt = {(Float64)config->sampleRate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bytes, 1, bytes, (UInt32)_channels, 16, 0};
    OSStatus status = AudioQueueNewOutput(&fmt, audioReturned, (__bridge void *)self, nullptr, nullptr, 0, &_queue);
    for (int i = 0; !status && i < 8; ++i) {
        AudioQueueBufferRef buffer;
        status = AudioQueueAllocateBuffer(_queue, _samples * bytes, &buffer);
        if (!status) _free[_available++] = buffer;
    }
    if (status) [self closeAudio];
    return (int)status;
}
- (void)playAudio:(char *)data length:(int)length {
    if (!_queue || self.muted) return;
    AudioQueueBufferRef buffer;
    {
        std::lock_guard<std::mutex> guard(_audioLock);
        if (!_available) return; // Bound latency if the output device stalls.
        buffer = _free[--_available];
    }
    int count = opus_multistream_decode(_opus, (unsigned char *)data, length, (opus_int16 *)buffer->mAudioData, _samples, 0);
    if (count <= 0) { [self returnBuffer:buffer]; return; }
    buffer->mAudioDataByteSize = (UInt32)(count * _channels * sizeof(opus_int16));
    if (AudioQueueEnqueueBuffer(_queue, buffer, 0, nullptr)) { [self returnBuffer:buffer]; return; }
    if (++_audioPackets >= 2 && !_started) _started = AudioQueueStart(_queue, nullptr) == noErr;
}
- (void)closeAudio {
    if (_queue) { AudioQueueDispose(_queue, true); _queue = nullptr; }
    if (_opus) { opus_multistream_decoder_destroy(_opus); _opus = nullptr; }
}
- (void)dealloc {
    [self closeAudio];
    if (_format) CFRelease(_format);
}
@end
