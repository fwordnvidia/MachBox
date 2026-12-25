#!/usr/bin/env python3
"""MachBox v0.5.0 Phase-3 source contracts.

Covers the audio-latency fix in the Bloodborne runtime, the 32-bit EDR layer and
the Schmitt-trigger frame-interpolation policy, plus the x86 Madeira
MetalFX/RCAS/Auto-HDR/fps-cap path and the sticky drawer header.
"""
from __future__ import annotations

import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = Path(os.environ.get(
    "BLOODBORNE_RUNTIME",
    str(Path(__file__).resolve().parent.parent.parent / "bloodborne-runtime"),
))
MADEIRA_WORK = ROOT / "build" / "madeira-work" / "dxmt"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class Phase3AudioTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.audio = read(RUNTIME / "src/runtime_audio.c")
        cls.threads = read(RUNTIME / "src/runtime_thread.c")
        cls.haptics = read(ROOT / "container/controller_haptics.m")
        cls.haptics_core = read(ROOT / "container/controller_haptics_core.h")

    def test_no_silence_prefill_before_real_pcm(self) -> None:
        self.assertNotIn("static const unsigned char silence", self.audio)
        self.assertNotIn("SDL_PutAudioStreamData(p->stream,silence", self.audio)
        self.assertIn("trim_stream_queue(p, (int)out_bytes, out_ch, (int)out_bytes);", self.audio)
        self.assertIn("SDL_GetAudioStreamQueued(p->stream)", self.audio)
        self.assertIn("SDL_GetAudioStreamData(p->stream, scratch, chunk)", self.audio)
        self.assertIn("const int max_45ms = (48000 * 45 / 1000) * frame_bytes;", self.audio)
        self.assertIn("int max_queued = 8 * out_bytes;", self.audio)
        # The 48 kHz pacer must not skip sleeps just because the queue is full: that
        # produced without bound and made the clamp discard almost every buffer.
        self.assertNotIn("queued_now <= 3*(int)out_bytes", self.audio)
        self.assertIn("else if (p->next_deadline_ns>now) sleep_until(p->next_deadline_ns);", self.audio)
        self.assertIn("silence_spliced=%u", self.audio)
        self.assertIn("trim_events=%u", self.audio)

    def test_audio_threads_are_user_interactive_and_never_backoff(self) -> None:
        self.assertIn('strstr(name,"FMOD")', self.threads)
        self.assertIn('strstr(name,"Audio")', self.threads)
        self.assertIn('strstr(name,"Sound")', self.threads)
        self.assertIn("if (runtime_is_audio_thread(name)) return 1;", self.threads)
        self.assertIn("!runtime_audio_thread && bb_thread_qos_self() == QOS_CLASS_UTILITY",
                      self.threads)

    def test_audio_haptics_submission_is_lock_free(self) -> None:
        fn = between(self.haptics,
                     "void machbox_haptics_submit_audio_pcm_f32(",
                     "void machbox_haptics_submit_audio_pcm_s16(")
        self.assertIn("mc_haptics_lf_submit_pcm_f32", fn)
        self.assertNotIn("pthread_mutex_lock", fn)
        self.assertNotIn("_lock", fn)
        self.assertNotIn("CHHapticEngine", fn)
        self.assertIn("static inline bool mc_haptics_lf_submit_pcm_f32", self.haptics_core)


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class Phase3HdrAndFiTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.present = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_present.mm")
        cls.mfx = read(RUNTIME / "gpu/shim/bbport_metalfx.mm")
        cls.hud = read(ROOT / "container/unified_hud.m")

    def test_bb_hdr_layer_is_32bit_bgr10_xr(self) -> None:
        self.assertIn("layer.pixelFormat = want_hdr ? MTLPixelFormatBGR10_XR : MTLPixelFormatBGRA8Unorm;",
                      self.present)
        self.assertNotIn("want_hdr ? MTLPixelFormatRGBA16Float", self.present)
        self.assertIn("bool IsHdrColorFormat(MTLPixelFormat format)", self.present)
        self.assertIn("format == MTLPixelFormatBGR10_XR", self.present)
        self.assertIn("BuildPresentPipeline(p->library, device, MTLPixelFormatBGR10_XR)", self.present)
        self.assertIn("IsHdrColorFormat(drawable.texture.pixelFormat)", self.present)
        self.assertIn("BGR10_XR 10-bit EDR", self.present)
        self.assertIn("Auto-HDR (10-bit EDR)", self.hud)
        self.assertIn("32-bit BGR10_XR 10-bit EDR", self.hud)
        self.assertNotIn("FP16 输出", self.hud)

    def test_fi_has_schmitt_trigger_hysteresis_and_cooldown(self) -> None:
        self.assertIn("constexpr double kYieldSimDt = 1.0 / 13.5;", self.mfx)
        self.assertIn("constexpr double kRecoverSimDt = 1.0 / 16.5;", self.mfx)
        self.assertIn("s.low_fps_streak >= 30", self.mfx)
        self.assertIn("s.recovery_streak >= 15", self.mfx)
        self.assertNotIn("kMinInterpSimDt = 1.0 / 24.0", self.mfx)
        self.assertIn("One blit encoder for both depth and motion", self.mfx)


_MADEIRA_PRESENT_SRC = (
    ROOT / "build/madeira-work/dxmt/src/d3d11/d3d11_swapchain.cpp",
    ROOT / "build/madeira-work/dxmt/src/dxmt/dxmt_presenter.cpp",
    ROOT / "build/madeira-work/dxmt/src/winemetal/unix/winemetal_unix.c",
)


@unittest.skipUnless(
    all(p.is_file() for p in _MADEIRA_PRESENT_SRC),
    "DXMT sources not present under build/madeira-work (clean clone / CI)",
)
class Phase3X86AndDrawerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.hud = read(ROOT / "container/unified_hud.m")
        cls.plugin = read(ROOT / "container/madeira_full_plugin.mm")
        cls.main = read(ROOT / "container/main.m")
        cls.swapchain = read(
            ROOT / "build/madeira-work/dxmt/src/d3d11/d3d11_swapchain.cpp")
        cls.presenter = read(ROOT / "build/madeira-work/dxmt/src/dxmt/dxmt_presenter.cpp")
        cls.winemetal = read(
            ROOT / "build/madeira-work/dxmt/src/winemetal/unix/winemetal_unix.c")

    def test_x86_postprocess_uses_real_metalfx_rcas_and_10bit_edr(self) -> None:
        p = self.plugin
        self.assertIn("MTLFXSpatialScalerDescriptor", p)
        self.assertIn("newSpatialScalerWithDevice", p)
        self.assertIn("MTLFXSpatialScalerColorProcessingModePerceptual", p)
        self.assertIn("AMD RCAS", p)   # shader comment / path
        self.assertIn("float3 wgt = amp * peak;", p)
        self.assertIn("MTLPixelFormatBGR10_XR", p)
        self.assertIn("MCX86IsHdrFormat", p)
        self.assertIn("machbox_madeira_present_postprocess", p)
        self.assertIn("machbox_madeira_present_config", p)
        self.assertIn("machbox_madeira_present_pace", p)
        self.assertIn("machbox_madeira_set_present_target", p)
        self.assertIn("machbox_madeira_set_hdr_headroom", p)
        self.assertIn("shader-readable copy", p)
        self.assertIn("MTLTextureUsageShaderRead", p)

    def test_dxmt_presenter_and_winemetal_call_host_services(self) -> None:
        self.assertIn("machbox_madeira_present_config(", self.presenter)
        self.assertIn("machbox_madeira_present_postprocess", self.presenter)
        self.assertIn("WMTPixelFormatBGR10_XR", self.presenter)
        self.assertIn("WMTColorSpaceHDR_scRGB", self.presenter)
        self.assertIn("machbox_madeira_present_pace", self.winemetal)
        self.assertIn("machbox_madeira_framegen_enabled", self.winemetal)
        self.assertIn("machbox_madeira_note_framegen_status", self.winemetal)
        self.assertIn("machbox_madeira_framegen_enabled", self.plugin)
        self.assertIn("machbox_madeira_note_framegen_status", self.plugin)
        self.assertIn("machbox_madeira_get_x86_pipeline_status", self.plugin)
        self.assertIn("presentUserCap", self.winemetal)
        self.assertIn("D3D11_BIND_SHADER_RESOURCE", self.swapchain)
        self.assertIn("machbox_madeira_set_present_target", self.main)
        self.assertIn("machbox_madeira_set_hdr_headroom", self.main)
        self.assertIn("machbox_touch_compute_aspect_fit_rect", self.main)

    def test_x86_hud_controls_and_defaults(self) -> None:
        h = self.hud
        self.assertIn("self.x86ResSeg", h)
        self.assertIn("self.x86UpscaleSeg", h)
        self.assertIn("self.x86FrameGenSwitch", h)
        self.assertIn("self.x86RcasSeg", h)
        self.assertIn("self.x86HdrSeg", h)
        self.assertIn("MCX86RenderRes", h)
        self.assertIn("MCX86MetalFxUpscale", h)
        self.assertIn("MCX86FrameGen", h)
        self.assertIn("MCX86RcasMode", h)
        self.assertIn("MCX86AutoHdr", h)
        self.assertIn("onX86ResChanged", h)
        self.assertIn("onX86UpscaleChanged", h)
        self.assertIn("onX86FrameGenChanged", h)
        self.assertIn("onX86RcasChanged", h)
        self.assertIn("onX86HdrChanged", h)
        self.assertIn("MetalFX 空间超分", h)
        self.assertIn("MetalFX 2× 光流插帧", h)
        self.assertIn("AMD RCAS 锐化", h)
        self.assertIn("开启 (10-bit EDR)", h)
        self.assertIn("@[fpsCapRow, x86ResRow, x86UpRow, x86FgRow, x86RcasRow, x86HdrRow, x86Note]", h)
        # The frame cap is shared with x86 through MCFrameCap; the pace hook reads it.
        self.assertIn('setObject:@"auto" forKey:@"MCFrameCap"', h)
        self.assertIn('stringForKey:@"MCFrameCap"', self.plugin)

    def test_sticky_drawer_header_is_outside_scroll(self) -> None:
        h = self.hud
        self.assertIn("UIStackView *fixedHeader = [UIStackView new];", h)
        self.assertIn("[panel addSubview:fixedHeader];", h)
        self.assertIn("[fixedHeader addArrangedSubview:hdrRow];", h)
        self.assertIn("[fixedHeader addArrangedSubview:telemetry];", h)
        self.assertIn("[fixedHeader addArrangedSubview:tabSeg];", h)
        self.assertIn("[fixedHeader addArrangedSubview:headerSep];", h)
        self.assertIn("[panelScroll.topAnchor constraintEqualToAnchor:fixedHeader.bottomAnchor constant:8]",
                      h)
        self.assertNotIn("[rootStack addArrangedSubview:hdrRow];", h)
        self.assertNotIn("[rootStack addArrangedSubview:telemetry];", h)
        self.assertNotIn("[rootStack addArrangedSubview:tabSeg];", h)


if __name__ == "__main__":
    unittest.main(verbosity=2)
