/*
 * sp_ios_audio.m - iOS audio backend for the fake DirectSound buffer (the iOS counterpart of
 * runtime/platform/macos/src/sp_coreaudio.c, same sp_audio_backend interface).
 *
 * macOS opens one default-output AudioUnit per playing buffer. iOS has a single output unit per app
 * (RemoteIO), so here one RemoteIO unit runs for the life of the process and mixes the playing buffers itself:
 * each buffer is a voice with its own AudioConverter (the buffer's PCM format and rate -> 32-bit float at the
 * hardware rate, Apple's sample-rate converter, as the macOS unit's built-in converter does) and its own gain
 * (IDirectSoundBuffer::SetVolume, applied in the mix as kHALOutputParam_Volume is on macOS).
 *
 * Timing: as on macOS, the render callback's host time plus the output latency (AVAudioSession outputLatency +
 * IOBufferDuration) is passed to sp_dsbuf_render, so the play cursor tracks what is heard.
 *
 * Threading: the voice table is changed under g_lock by the game thread (open/close); the render callback only
 * try-locks it, so a callback that meets a change in progress outputs silence instead of waiting.
 * Our own code; no game code.
 */
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sp_dsound.h"

#define MAXV 128
#define MAXF 4096             /* largest render callback, frames */

typedef struct voice {
    int used;
    _Atomic int playing;
    _Atomic float gain;
    sp_dsbuf *b;
    AudioConverterRef conv;
    uint32_t ch, block;
    uint64_t host_ns;         /* the time the current output block is heard (input proc) */
    uint32_t pulled;          /* source frames handed to the converter in this callback */
    double src_rate;
    uint8_t *src;             /* source frames for the converter */
    uint32_t src_cap;         /* frames */
    float *out;               /* converted interleaved float, MAXF frames */
} voice;

static voice g_v[MAXV];
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static AudioUnit g_rio;
static int g_rio_ok;
static double g_rate = 48000.0;
static uint64_t g_latency_ns;
static mach_timebase_info_data_t g_tb;
static id g_interrupt_observer;

uint64_t sp_host_now_ns(void);

static uint64_t mach_ns(uint64_t t) { return t * g_tb.numer / g_tb.denom; }

static OSStatus conv_input(AudioConverterRef c, UInt32 *npackets, AudioBufferList *io, AudioStreamPacketDescription **desc,
                           void *ref)
{
    (void)c; (void)desc;
    voice *v = ref;
    UInt32 n = *npackets;
    if (n > v->src_cap) n = v->src_cap;
    /* several pulls can make one output block: each starts where the previous one ends in time */
    sp_dsbuf_render(v->b, v->src, n, v->host_ns + (uint64_t)(v->pulled * 1e9 / v->src_rate));
    v->pulled += n;
    io->mNumberBuffers = 1;
    io->mBuffers[0].mData = v->src;
    io->mBuffers[0].mDataByteSize = n * v->block;
    io->mBuffers[0].mNumberChannels = v->ch;
    *npackets = n;
    return noErr;
}

static OSStatus render_cb(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                          UInt32 nframes, AudioBufferList *io)
{
    (void)ref; (void)bus;
    float *L = io->mBuffers[0].mData, *R = io->mNumberBuffers > 1 ? io->mBuffers[1].mData : NULL;
    memset(L, 0, nframes * sizeof(float));
    if (R) memset(R, 0, nframes * sizeof(float));
    if (nframes > MAXF || !os_unfair_lock_trylock(&g_lock)) {
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    uint64_t host_ns = ((ts->mFlags & kAudioTimeStampHostTimeValid) ? mach_ns(ts->mHostTime) : sp_host_now_ns()) +
                       g_latency_ns;
    int any = 0;
    for (int i = 0; i < MAXV; i++) {
        voice *v = &g_v[i];
        if (!v->used || !atomic_load_explicit(&v->playing, memory_order_acquire)) continue;
        v->host_ns = host_ns;
        v->pulled = 0;
        UInt32 got = nframes;
        AudioBufferList ob = {1, {{v->ch, nframes * v->ch * (UInt32)sizeof(float), v->out}}};
        OSStatus st = AudioConverterFillComplexBuffer(v->conv, conv_input, v, &got, &ob, NULL);
        if (st != noErr) continue;
        float g = atomic_load_explicit(&v->gain, memory_order_relaxed);
        const float *s = v->out;
        if (v->ch == 1) {
            for (UInt32 k = 0; k < got; k++) {
                float x = s[k] * g;
                L[k] += x;
                if (R) R[k] += x;
            }
        } else {
            for (UInt32 k = 0; k < got; k++) {
                L[k] += s[k * v->ch] * g;
                if (R) R[k] += s[k * v->ch + 1] * g;
            }
        }
        any = 1;
    }
    os_unfair_lock_unlock(&g_lock);
    if (!any) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

static void update_latency(void)
{
    AVAudioSession *s = AVAudioSession.sharedInstance;
    double lat = s.outputLatency + s.IOBufferDuration;
    Float64 au = 0;
    UInt32 sz = sizeof au;
    if (g_rio) AudioUnitGetProperty(g_rio, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &au, &sz);
    g_latency_ns = (uint64_t)((lat + au) * 1e9);
}

static int rio_start(void)
{
    if (g_rio_ok) return 0;
    mach_timebase_info(&g_tb);
    @autoreleasepool {
        AVAudioSession *s = AVAudioSession.sharedInstance;
        NSError *err = nil;
        /* SoloAmbient (the default for games): silenced by the ring/silent switch, other audio stops */
        [s setCategory:AVAudioSessionCategorySoloAmbient error:&err];
        [s setPreferredIOBufferDuration:0.010 error:&err];
        if (![s setActive:YES error:&err])
            fprintf(stderr, "sp_ios_audio: AVAudioSession setActive failed: %s\n", err.description.UTF8String);
        g_rate = s.sampleRate > 0 ? s.sampleRate : 48000.0;
        if (!g_interrupt_observer)
            g_interrupt_observer = [NSNotificationCenter.defaultCenter
                addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:nil
                        usingBlock:^(NSNotification *n) {
                            NSUInteger t = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
                            if (t == AVAudioSessionInterruptionTypeEnded && g_rio) {
                                [AVAudioSession.sharedInstance setActive:YES error:nil];
                                AudioOutputUnitStart(g_rio);
                            }
                        }];
    }
    AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &d);
    if (!comp || AudioComponentInstanceNew(comp, &g_rio) != noErr) {
        fprintf(stderr, "sp_ios_audio: no RemoteIO unit\n");
        g_rio = NULL;
        return -1;
    }
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = g_rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    f.mChannelsPerFrame = 2;
    f.mBitsPerChannel = 32;
    f.mBytesPerFrame = 4;
    f.mBytesPerPacket = 4;
    f.mFramesPerPacket = 1;
    UInt32 maxf = MAXF;
    OSStatus st = AudioUnitSetProperty(g_rio, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
    AURenderCallbackStruct cb = {render_cb, NULL};
    if (st == noErr)
        st = AudioUnitSetProperty(g_rio, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr)
        AudioUnitSetProperty(g_rio, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxf, sizeof maxf);
    if (st == noErr) st = AudioUnitInitialize(g_rio);
    if (st == noErr) st = AudioOutputUnitStart(g_rio);
    if (st != noErr) {
        fprintf(stderr, "sp_ios_audio: RemoteIO setup failed (%d)\n", (int)st);
        AudioComponentInstanceDispose(g_rio);
        g_rio = NULL;
        return -1;
    }
    update_latency();
    g_rio_ok = 1;
    fprintf(stderr, "sp_ios_audio: RemoteIO running at %.0f Hz, output latency %.1f ms\n", g_rate, g_latency_ns / 1e6);
    return 0;
}

static int ca_open(sp_dsbuf *b, const sp_waveformatex *f, void **handle)
{
    if (rio_start()) return -1;
    if (f->nChannels < 1 || f->nChannels > 8 || !f->nBlockAlign) return -1;
    AudioStreamBasicDescription in = {0}, out = {0};
    in.mSampleRate = f->nSamplesPerSec;
    in.mFormatID = kAudioFormatLinearPCM;
    in.mFormatFlags = kAudioFormatFlagIsPacked | (f->wBitsPerSample > 8 ? kAudioFormatFlagIsSignedInteger : 0);
    in.mChannelsPerFrame = f->nChannels;
    in.mBitsPerChannel = f->wBitsPerSample;
    in.mBytesPerFrame = f->nBlockAlign;
    in.mFramesPerPacket = 1;
    in.mBytesPerPacket = f->nBlockAlign;
    out.mSampleRate = g_rate;
    out.mFormatID = kAudioFormatLinearPCM;
    out.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    out.mChannelsPerFrame = f->nChannels;
    out.mBitsPerChannel = 32;
    out.mBytesPerFrame = 4 * f->nChannels;
    out.mFramesPerPacket = 1;
    out.mBytesPerPacket = 4 * f->nChannels;
    AudioConverterRef conv = NULL;
    OSStatus st = AudioConverterNew(&in, &out, &conv);
    if (st != noErr) {
        fprintf(stderr, "sp_ios_audio: AudioConverterNew(%u Hz, %u ch, %u bit) failed (%d)\n", (unsigned)f->nSamplesPerSec,
                (unsigned)f->nChannels, (unsigned)f->wBitsPerSample, (int)st);
        return -1;
    }
    UInt32 q = kAudioConverterQuality_High;
    AudioConverterSetProperty(conv, kAudioConverterSampleRateConverterQuality, sizeof q, &q);
    /* the most source frames one callback can ask for: MAXF output frames at the rate ratio, plus the SRC's lookahead */
    uint32_t cap = (uint32_t)((double)MAXF * f->nSamplesPerSec / g_rate) + 1024;
    uint8_t *src = malloc((size_t)cap * f->nBlockAlign);
    float *o = malloc((size_t)MAXF * f->nChannels * sizeof(float));
    if (!src || !o) { free(src); free(o); AudioConverterDispose(conv); return -1; }
    os_unfair_lock_lock(&g_lock);
    int i;
    for (i = 0; i < MAXV && g_v[i].used; i++) {}
    if (i == MAXV) {
        os_unfair_lock_unlock(&g_lock);
        fprintf(stderr, "sp_ios_audio: more than %d sound buffers\n", MAXV);
        free(src); free(o); AudioConverterDispose(conv);
        return -1;
    }
    voice *v = &g_v[i];
    memset(v, 0, sizeof *v);
    v->b = b;
    v->conv = conv;
    v->ch = f->nChannels;
    v->block = f->nBlockAlign;
    v->src_rate = f->nSamplesPerSec;
    v->src = src;
    v->src_cap = cap;
    v->out = o;
    atomic_store(&v->gain, 1.0f);
    v->used = 1;
    os_unfair_lock_unlock(&g_lock);
    *handle = v;
    return 0;
}

static int ca_start(void *h)
{
    voice *v = h;
    AudioConverterReset(v->conv);          /* no stale SRC history from before a stop */
    atomic_store_explicit(&v->playing, 1, memory_order_release);
    return 0;
}

static int ca_stop(void *h)
{
    voice *v = h;
    os_unfair_lock_lock(&g_lock);          /* returns once no callback is rendering this voice */
    atomic_store(&v->playing, 0);
    os_unfair_lock_unlock(&g_lock);
    return 0;
}

static void ca_close(void *h)
{
    voice *v = h;
    os_unfair_lock_lock(&g_lock);
    atomic_store(&v->playing, 0);
    v->used = 0;
    AudioConverterRef c = v->conv;
    uint8_t *s = v->src;
    float *o = v->out;
    v->conv = NULL, v->src = NULL, v->out = NULL, v->b = NULL;
    os_unfair_lock_unlock(&g_lock);
    AudioConverterDispose(c);
    free(s);
    free(o);
}

static int ca_set_volume(void *h, float gain)
{
    atomic_store(&((voice *)h)->gain, gain);
    return 0;
}

/* The app in the background (ios/platform/sp_ios_window.m holds the game): output stops, so the game's streaming
 * buffers do not loop what is in them; it restarts when the app is back. */
void sp_ios_audio_pause(int on)
{
    if (!g_rio) return;
    if (on) AudioOutputUnitStop(g_rio);
    else {
        [AVAudioSession.sharedInstance setActive:YES error:nil];
        AudioOutputUnitStart(g_rio);
    }
}

uint64_t sp_coreaudio_output_latency_ns(double *rate_out, uint32_t *frames_out)
{
    if (!g_rio_ok) rio_start();
    update_latency();
    if (rate_out) *rate_out = g_rate;
    if (frames_out) *frames_out = (uint32_t)(g_latency_ns * g_rate / 1e9);
    return g_latency_ns;
}

int sp_coreaudio_device_time(double *sample_time, uint64_t *host_ns)
{
    (void)sample_time; (void)host_ns;
    return 0;                                /* no device clock query on iOS */
}

uint64_t sp_coreaudio_handle_latency_ns(void *h) { (void)h; return g_latency_ns; }

static const sp_audio_backend g_ca = {ca_open, ca_start, ca_stop, ca_close, ca_set_volume};
const sp_audio_backend *sp_coreaudio_backend(void) { return &g_ca; }
