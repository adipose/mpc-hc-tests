// mkwmv3.exe <out.wmv> <width> <height> <fps> <seconds> <bitrate> - a WMV3 (Windows Media Video 9) + WMA clip from
// Media Foundation's own encoders: moving bars and a tone. The clip used for #4257 is
//   mkwmv3 clip-wmv3.wmv 800 600 5 40 528549
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <math.h>
#include <stdio.h>
#include <vector>
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "ole32.lib")
#define CK(x) do { HRESULT h_ = (x); if (FAILED(h_)) { printf("%s failed %08lx (line %d)\n", #x, h_, __LINE__); return 1; } } while (0)

static HRESULT Send(IMFSinkWriter* w, DWORD stream, const void* data, DWORD n, LONGLONG t, LONGLONG dur)
{
    IMFMediaBuffer* b; IMFSample* s; BYTE* p;
    HRESULT hr = MFCreateMemoryBuffer(n, &b);
    if (FAILED(hr)) return hr;
    b->Lock(&p, nullptr, nullptr); memcpy(p, data, n); b->Unlock(); b->SetCurrentLength(n);
    MFCreateSample(&s); s->AddBuffer(b); s->SetSampleTime(t); s->SetSampleDuration(dur);
    hr = w->WriteSample(stream, s);
    s->Release(); b->Release();
    return hr;
}

int wmain(int argc, wchar_t** argv)
{
    if (argc < 7) return 2;
    UINT32 W = _wtoi(argv[2]), H = _wtoi(argv[3]), fps = _wtoi(argv[4]), secs = _wtoi(argv[5]), rate = _wtoi(argv[6]);
    CK(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
    CK(MFStartup(MF_VERSION));
    IMFSinkWriter* w;
    CK(MFCreateSinkWriterFromURL(argv[1], nullptr, nullptr, &w));
    IMFMediaType *vo, *vi, *ai;
    DWORD vs, as;
    CK(MFCreateMediaType(&vo));
    vo->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video); vo->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_WMV3);
    vo->SetUINT32(MF_MT_AVG_BITRATE, rate); vo->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(vo, MF_MT_FRAME_SIZE, W, H); MFSetAttributeRatio(vo, MF_MT_FRAME_RATE, fps, 1);
    MFSetAttributeRatio(vo, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    CK(w->AddStream(vo, &vs));
    IMFCollection* c;
    CK(MFTranscodeGetAudioOutputAvailableTypes(MFAudioFormat_WMAudioV8, MFT_ENUM_FLAG_ALL, nullptr, &c));
    DWORD n = 0; c->GetElementCount(&n);
    IMFMediaType* ao = nullptr;
    for (DWORD i = 0; i < n && !ao; i++) {
        IUnknown* u; IMFMediaType* t;
        c->GetElement(i, &u); u->QueryInterface(&t); u->Release();
        UINT32 sr = MFGetAttributeUINT32(t, MF_MT_AUDIO_SAMPLES_PER_SECOND, 0), ch = MFGetAttributeUINT32(t, MF_MT_AUDIO_NUM_CHANNELS, 0);
        if (sr == 44100 && ch == 2) ao = t; else t->Release();
    }
    if (!ao) { printf("no 44.1 kHz stereo WMA type\n"); return 1; }
    CK(w->AddStream(ao, &as));
    CK(MFCreateMediaType(&vi));
    vi->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video); vi->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
    vi->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(vi, MF_MT_FRAME_SIZE, W, H); MFSetAttributeRatio(vi, MF_MT_FRAME_RATE, fps, 1);
    MFSetAttributeRatio(vi, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    CK(w->SetInputMediaType(vs, vi, nullptr));
    CK(MFCreateMediaType(&ai));
    ai->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio); ai->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
    ai->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2); ai->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, 44100);
    ai->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16); ai->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, 4);
    ai->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 176400); ai->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
    CK(w->SetInputMediaType(as, ai, nullptr));
    CK(w->BeginWriting());
    std::vector<UINT32> px(W * H);
    UINT32 aps = 44100 / fps;
    std::vector<short> pcm(aps * 2);
    LONGLONG dur = 10000000 / fps;
    for (UINT32 f = 0; f < fps * secs; f++) {
        for (UINT32 y = 0; y < H; y++) for (UINT32 x = 0; x < W; x++)
            px[y * W + x] = ((x + f * 16) / 50 & 1 ? 0x204080 : 0xE0C040) ^ ((y + f * 8) / 40 & 1 ? 0x3F3F3F : 0);
        CK(Send(w, vs, px.data(), W * H * 4, f * dur, dur));
        for (UINT32 i = 0; i < aps; i++) pcm[i * 2] = pcm[i * 2 + 1] = (short)(3000 * sin((f * aps + i) * 6.2831853 * 440 / 44100));
        CK(Send(w, as, pcm.data(), aps * 4, f * dur, dur));
    }
    CK(w->Finalize());
    printf("wrote %ls\n", argv[1]);
    return 0;
}
