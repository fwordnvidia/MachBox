#!/usr/bin/env python3
"""Compiled & integration behavior tests for runtime shims and pack_game wiring."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import ctypes
import json
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import macho  # noqa: E402
import pack_game  # noqa: E402


def _create_minimal_mac_app(root_dir, app_name, c_src, link_frameworks=()):
    app_dir = os.path.join(root_dir, f"{app_name}.app")
    macos_dir = os.path.join(app_dir, "Contents", "MacOS")
    os.makedirs(macos_dir, exist_ok=True)
    src_path = os.path.join(root_dir, f"{app_name}.c")
    with open(src_path, "w", encoding="utf-8") as f:
        f.write(c_src)
    exe_path = os.path.join(macos_dir, app_name)
    cmd = ["clang", "-target", "arm64-apple-macos13.0", "-Wl,-headerpad_max_install_names", src_path, "-o", exe_path]
    for fw in link_frameworks:
        cmd.extend(["-framework", fw])
    subprocess.run(cmd, check=True, capture_output=True, text=True)
    plist = {
        "CFBundleIdentifier": f"com.test.{app_name.lower()}",
        "CFBundleExecutable": app_name,
        "CFBundleName": app_name,
        "CFBundlePackageType": "APPL",
    }
    with open(os.path.join(app_dir, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump(plist, f)
    return app_dir


def _find_or_boot_ios_simulator():
    if sys.platform != "darwin" or not shutil.which("xcrun"):
        return None
    try:
        raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"], text=True, timeout=10)
        data = json.loads(raw)
    except Exception:
        return None
    candidates = []
    for runtime, devs in data.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        for dev in devs:
            if not dev.get("isAvailable"):
                continue
            if dev.get("state") == "Booted":
                return dev["udid"]
            if "iPhone" in dev.get("name", ""):
                candidates.append(dev["udid"])
    for udid in candidates[:1]:
        try:
            r = subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True, text=True, timeout=30)
            if r.returncode == 0:
                st = subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], capture_output=True, timeout=120)
                if st.returncode == 0:
                    return udid
        except Exception:
            return None
    return None


class TestRuntimeShimsAndPacking(unittest.TestCase):
    def test_steam_metadata_auto_discovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            # 1. sibling steam_data.json
            src1 = os.path.join(tmp, "g1")
            os.makedirs(src1)
            with open(os.path.join(src1, "steam_data.json"), "w", encoding="utf-8") as f:
                json.dump({"app_id": 1942280}, f)
            self.assertEqual(pack_game._discover_local_steam_app_id(src1), "1942280")

            # 2. sibling steam_appid.txt
            src2 = os.path.join(tmp, "g2")
            os.makedirs(src2)
            with open(os.path.join(src2, "steam_appid.txt"), "w", encoding="utf-8") as f:
                f.write("2379780\n")
            self.assertEqual(pack_game._discover_local_steam_app_id(src2), "2379780")

            # 3. parent steamapps/appmanifest_*.acf matching installdir
            steamapps = os.path.join(tmp, "steamapps")
            install_dir = os.path.join(steamapps, "common", "Balatro")
            os.makedirs(install_dir)
            with open(os.path.join(steamapps, "appmanifest_2379780.acf"), "w", encoding="utf-8") as f:
                f.write('"AppState"\n{\n\t"appid"\t\t"2379780"\n\t"installdir"\t\t"Balatro"\n}\n')
            self.assertEqual(pack_game._discover_local_steam_app_id(install_dir), "2379780")

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("clang"), "macOS clang required")
    def test_audiotoolbox_alias_and_steam_pack_wiring(self):
        shims_json = os.path.join(ROOT, "tools", "base_shims.json")
        if not os.path.isfile(shims_json):
            self.skipTest("tools/base_shims.json not found")
        with tempfile.TemporaryDirectory() as tmp:
            src_root = os.path.join(tmp, "src_game")
            os.makedirs(src_root)
            with open(os.path.join(src_root, "steam_data.json"), "w", encoding="utf-8") as f:
                json.dump({"app_id": "1942280", "name": "MockGame"}, f)
            app_dir = _create_minimal_mac_app(
                src_root,
                "MockAudioGame",
                """
                #include <AudioToolbox/AudioToolbox.h>
                #include <stddef.h>
                int main(void) {
                    AudioComponentDescription d = {0};
                    AudioComponent c = AudioComponentFindNext(NULL, &d);
                    return c ? 0 : 0;
                }
                """,
                link_frameworks=("AudioToolbox",),
            )
            out_dir = os.path.join(tmp, "packed")
            res = pack_game.pack_game_api(
                app_dir,
                out_dir,
                shims_json=shims_json,
                unsigned=True,
                no_xcode=True,
                repack_engine="none",
            )
            main_dylib = os.path.join(out_dir, res["manifest"]["dylib_rel"])
            deps = macho.get_dependents(main_dylib)
            self.assertIn("@executable_path/Frameworks/libShim_AudioUnit.dylib", deps)
            self.assertFalse(any("AudioToolbox.framework" in d for d in deps), deps)
            self.assertEqual(res["manifest"].get("steam_app_id"), "1942280")
            self.assertTrue(os.path.isfile(os.path.join(out_dir, "Mac", "steam_data.json")))
            for p in (
                os.path.join(out_dir, "Mac", "steam_appid.txt"),
                os.path.join(out_dir, "Mac", "Contents", "MacOS", "steam_appid.txt"),
            ):
                with open(p, "r", encoding="utf-8") as f:
                    self.assertEqual(f.read().strip(), "1942280")

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("clang"), "macOS clang required")
    def test_pack_game_adds_loader_path_rpath_for_plugin_dylib(self):
        shims_json = os.path.join(ROOT, "tools", "base_shims.json")
        if not os.path.isfile(shims_json):
            self.skipTest("tools/base_shims.json not found")
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = _create_minimal_mac_app(
                tmp,
                "MockPluginHost",
                "int main(void) { return 0; }\n",
            )
            plugins_dir = os.path.join(app_dir, "Contents", "PlugIns")
            os.makedirs(plugins_dir, exist_ok=True)
            sib_src = os.path.join(tmp, "sib.c")
            plug_src = os.path.join(tmp, "plug.c")
            with open(sib_src, "w", encoding="utf-8") as f:
                f.write("int sib_fn(void) { return 7; }\n")
            with open(plug_src, "w", encoding="utf-8") as f:
                f.write("extern int sib_fn(void); int plug_fn(void) { return sib_fn(); }\n")
            sib_dylib = os.path.join(plugins_dir, "libSibling.dylib")
            plug_dylib = os.path.join(plugins_dir, "libPlugin.dylib")
            subprocess.run([
                "clang", "-target", "arm64-apple-macos13.0", "-dynamiclib",
                "-install_name", "@rpath/libSibling.dylib",
                sib_src, "-o", sib_dylib,
            ], check=True, capture_output=True, text=True)
            subprocess.run([
                "clang", "-target", "arm64-apple-macos13.0", "-dynamiclib",
                "-Wl,-headerpad_max_install_names",
                sib_dylib, plug_src, "-o", plug_dylib,
            ], check=True, capture_output=True, text=True)
            self.assertNotIn("@loader_path", macho.get_rpaths(plug_dylib))

            out_dir = os.path.join(tmp, "packed")
            pack_game.pack_game_api(
                app_dir,
                out_dir,
                shims_json=shims_json,
                unsigned=True,
                no_xcode=True,
                repack_engine="none",
            )
            packed_plug = os.path.join(out_dir, "Mac", "Contents", "PlugIns", "libPlugin.dylib")
            self.assertIn("@loader_path", macho.get_rpaths(packed_plug))

    @unittest.skipUnless(sys.platform == "darwin" and platform.machine() == "arm64" and shutil.which("xcrun") and shutil.which("clang"), "Apple Silicon Xcode iOS Simulator required")
    def test_simulator_dlopen_rpath_and_opengl_gles3_fbo(self):
        udid = _find_or_boot_ios_simulator()
        if not udid:
            self.skipTest("No available iOS Simulator runtime found")
        r_sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], capture_output=True, text=True)
        if r_sdk.returncode != 0 or not os.path.isdir(r_sdk.stdout.strip()):
            self.skipTest("iphonesimulator SDK not installed")
        sdk = r_sdk.stdout.strip()

        with tempfile.TemporaryDirectory() as tmp:
            fw_dir = os.path.join(tmp, "fw")
            rpath_dir = os.path.join(tmp, "custom_rpath")
            os.makedirs(fw_dir)
            os.makedirs(rpath_dir)

            # 1. Build libShim_libSystem.dylib & libShim_OpenGL.dylib for arm64 iOS Simulator
            shim_sys = os.path.join(fw_dir, "libShim_libSystem.dylib")
            shim_gl = os.path.join(fw_dir, "libShim_OpenGL.dylib")
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc",
                "-target", "arm64-apple-ios17.0-simulator", "-dynamiclib", "-O2",
                "-Wno-incompatible-library-redeclaration",
                "-install_name", "@rpath/libShim_libSystem.dylib",
                "-framework", "Foundation",
                "-Wl,-reexport_library," + sdk + "/usr/lib/libSystem.B.tbd",
                os.path.join(ROOT, "shim", "overrides", "libSystem.m"),
                "-o", shim_sys,
            ], check=True, capture_output=True, text=True)

            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc",
                "-target", "arm64-apple-ios17.0-simulator", "-dynamiclib", "-O2",
                "-Wno-incompatible-library-redeclaration", "-DGLES_SILENCE_DEPRECATION=1",
                "-install_name", "@rpath/libShim_OpenGL.dylib",
                "-F" + sdk + "/System/Library/Frameworks",
                "-framework", "Foundation", "-framework", "OpenGLES",
                "-Wl,-reexport_framework,OpenGLES",
                os.path.join(ROOT, "shim", "overrides", "OpenGL.m"),
                "-o", shim_gl,
            ], check=True, capture_output=True, text=True)

            # 2. Build a helper plugin dylib placed inside custom_rpath/
            plug_src = os.path.join(tmp, "plug.c")
            with open(plug_src, "w", encoding="utf-8") as f:
                f.write("int plug_magic(void) { return 42; }\n")
            plug_dylib = os.path.join(rpath_dir, "libplug_rpath.dylib")
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang",
                "-target", "arm64-apple-ios17.0-simulator", "-dynamiclib",
                "-install_name", "@rpath/libplug_rpath.dylib",
                plug_src, "-o", plug_dylib,
            ], check=True, capture_output=True, text=True)

            # 3. Build Simulator probe executable testing libSystem.m dlopen & OpenGL.m shaders/FBOs on real EAGLContext
            probe_src = os.path.join(tmp, "sim_probe.m")
            with open(probe_src, "w", encoding="utf-8") as f:
                f.write(r'''
                #import <Foundation/Foundation.h>
                #import <OpenGLES/EAGL.h>
                #import <OpenGLES/ES3/gl.h>
                #import <OpenGLES/ES3/glext.h>
                #include <dlfcn.h>
                #include <stdio.h>
                #include <assert.h>

                extern void glDrawElementsBaseVertex(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint basevertex);
                extern void glTexImage2DMultisample(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height, GLboolean fixedsamplelocations);
                extern void glGetMultisamplefv(GLenum pname, GLuint index, GLfloat *val);
                extern GLint glGetFragDataIndex(GLuint program, const GLchar *name);
                extern void glSamplerParameterIiv(GLuint sampler, GLenum pname, const GLint *params);
                extern void glQueryCounter(GLuint id, GLenum target);
                extern void glGetQueryObjectui64v(GLuint id, GLenum pname, GLuint64 *params);

                int main(void) {
                    @autoreleasepool {
                        // A. dlopen @rpath + @loader_path + missing bare negative cache
                        void *h1 = dlopen("@rpath/libplug_rpath.dylib", RTLD_NOW);
                        assert(h1 != NULL && "dlopen @rpath failed");
                        int (*fn)(void) = (int (*)(void))dlsym(h1, "plug_magic");
                        assert(fn != NULL && fn() == 42);

                        void *h2 = dlopen("@loader_path/custom_rpath/libplug_rpath.dylib", RTLD_NOW);
                        assert(h2 != NULL && "dlopen @loader_path failed");

                        void *h3 = dlopen("nonexistent_bare_plugin_xyz", RTLD_NOW);
                        void *h4 = dlopen("nonexistent_bare_plugin_xyz", RTLD_NOW);
                        assert(h3 == NULL && h4 == NULL);

                        // B. OpenGL.m Desktop GLSL 330 -> GLES 300 + RGBA32F->RGBA16F / RGB8->RGBA8 FBO + swizzle
                        EAGLContext *ctx = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
                        assert(ctx != nil && [EAGLContext setCurrentContext:ctx]);

                        const char *vsSrc =
                            "#version 330 core\n"
                            "#line 0\n"
                            "in vec2 aPos;\n"
                            "void main() { gl_Position = vec4(aPos, 0.0, 1.0); }\n";
                        const char *fsSrc =
                            "#version 330 core\n"
                            "#line 0\n"
                            "out vec4 fragColor;\n"
                            "void main() { fragColor = vec4(0.25, 0.75, 0.5, 1.0); }\n";
                        const char *godotFsSrc =
                            "#version 330 core\n"
                            "#define USE_GLES_OVER_GL\n"
                            "#ifdef USE_GLES_OVER_GL\n"
                            "// Desktop path intentionally has no precision qualifiers\n"
                            "#else\n"
                            "precision highp float;\n"
                            "#endif\n"
                            "out vec4 fragColor;\n"
                            "void main() { fragColor = vec4(1.0, 0.5, 0.25, 1.0); }\n";
                        const char *godotCubemapFsSrc =
                            "#version 330\n"
                            "#define GLES_OVER_GL\n"
                            "precision highp float;\n"
                            "precision highp int;\n"
                            "uniform sampler2DArray source_dual_paraboloid_array;\n"
                            "in vec2 uv_interp;\n"
                            "out vec4 frag_color;\n"
                            "void main() { frag_color = texture(source_dual_paraboloid_array, vec3(uv_interp, 0.0)); }\n";

                        GLuint vs = glCreateShader(GL_VERTEX_SHADER);
                        glShaderSource(vs, 1, &vsSrc, NULL);
                        glCompileShader(vs);
                        GLint ok = 0;
                        glGetShaderiv(vs, GL_COMPILE_STATUS, &ok);
                        assert(ok == GL_TRUE && "Desktop 330 -> ES 300 VS compile failed");

                        GLuint fs = glCreateShader(GL_FRAGMENT_SHADER);
                        glShaderSource(fs, 1, &fsSrc, NULL);
                        glCompileShader(fs);
                        glGetShaderiv(fs, GL_COMPILE_STATUS, &ok);
                        assert(ok == GL_TRUE && "Desktop 330 -> ES 300 FS compile failed");

                        GLuint godotFs = glCreateShader(GL_FRAGMENT_SHADER);
                        glShaderSource(godotFs, 1, &godotFsSrc, NULL);
                        glCompileShader(godotFs);
                        glGetShaderiv(godotFs, GL_COMPILE_STATUS, &ok);
                        assert(ok == GL_TRUE && "Godot GLES_OVER_GL FS compile failed");

                        GLuint godotCubemapFs = glCreateShader(GL_FRAGMENT_SHADER);
                        glShaderSource(godotCubemapFs, 1, &godotCubemapFsSrc, NULL);
                        glCompileShader(godotCubemapFs);
                        glGetShaderiv(godotCubemapFs, GL_COMPILE_STATUS, &ok);
                        assert(ok == GL_TRUE && "Godot CubemapFilterShaderGLES3 sampler2DArray compile failed");

                        GLuint prog = glCreateProgram();
                        glAttachShader(prog, vs);
                        glAttachShader(prog, fs);
                        glLinkProgram(prog);
                        glGetProgramiv(prog, GL_LINK_STATUS, &ok);
                        assert(ok == GL_TRUE && "Program link failed");

                        GLuint texFloat = 0, texRGB = 0, fbo = 0;
                        glGenFramebuffers(1, &fbo);
                        glBindFramebuffer(GL_FRAMEBUFFER, fbo);

                        // Test GL_RGBA32F (0x8814) empty FBO texture -> downgraded to RGBA16F for iOS completeness
                        glGenTextures(1, &texFloat);
                        glBindTexture(GL_TEXTURE_2D, texFloat);
                        glTexImage2D(GL_TEXTURE_2D, 0, 0x8814 /* GL_RGBA32F */, 64, 64, 0, GL_RGBA, GL_FLOAT, NULL);
                        GLint swiz[4] = {GL_RED, GL_GREEN, GL_BLUE, GL_ONE};
                        glTexParameteriv(GL_TEXTURE_2D, 0x8E46 /* GL_TEXTURE_SWIZZLE_RGBA */, swiz);
                        assert(glGetError() == GL_NO_ERROR);
                        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texFloat, 0);
                        assert(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);

                        // Test GL_RGB8 (0x8051) empty FBO texture -> upgraded to RGBA8 for MetalGLRenderer completeness
                        glGenTextures(1, &texRGB);
                        glBindTexture(GL_TEXTURE_2D, texRGB);
                        glTexImage2D(GL_TEXTURE_2D, 0, 0x8051 /* GL_RGB8 */, 64, 64, 0, GL_RGB, GL_UNSIGNED_BYTE, NULL);
                        assert(glGetError() == GL_NO_ERROR);
                        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texRGB, 0);
                        assert(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);

                        // Test glDrawElementsBaseVertex (both basevertex=0 and basevertex=1 + attrib ptr restore)
                        GLuint bvVao = 0, bvVbo = 0, bvEbo = 0;
                        const GLfloat verts[8] = {0.f, 0.f, 1.f, 0.f, 0.f, 1.f, 1.f, 1.f};
                        const GLushort idxs[3] = {0, 1, 2};
                        glGenVertexArrays(1, &bvVao);
                        glBindVertexArray(bvVao);
                        glGenBuffers(1, &bvVbo);
                        glBindBuffer(GL_ARRAY_BUFFER, bvVbo);
                        glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
                        glGenBuffers(1, &bvEbo);
                        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, bvEbo);
                        glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof(idxs), idxs, GL_STATIC_DRAW);
                        glEnableVertexAttribArray(0);
                        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, (void *)0);
                        glUseProgram(prog);
                        glDrawElementsBaseVertex(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, (void *)0, 0);
                        assert(glGetError() == GL_NO_ERROR);
                        glDrawElementsBaseVertex(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, (void *)0, 1);
                        assert(glGetError() == GL_NO_ERROR);
                        void *restoredPtr = (void *)0xdeadbeef;
                        glGetVertexAttribPointerv(0, GL_VERTEX_ATTRIB_ARRAY_POINTER, &restoredPtr);
                        assert(restoredPtr == NULL && "glDrawElementsBaseVertex did not restore attrib pointer");

                        // Test GL 3.2/3.3 compat & timestamp query entry points
                        glTexImage2DMultisample(0x9100 /* GL_TEXTURE_2D_MULTISAMPLE */, 4, GL_RGBA8, 16, 16, GL_TRUE);
                        GLfloat samplePos[2] = {0.f, 0.f};
                        glGetMultisamplefv(0x8E50 /* GL_SAMPLE_POSITION */, 0, samplePos);
                        assert(samplePos[0] == 0.5f && samplePos[1] == 0.5f);
                        assert(glGetFragDataIndex(prog, "fragColor") == 0);
                        GLuint samp = 0;
                        glGenSamplers(1, &samp);
                        GLint wrapMode = GL_CLAMP_TO_EDGE;
                        glSamplerParameterIiv(samp, GL_TEXTURE_WRAP_S, &wrapMode);
                        GLuint qid = 0;
                        glGenQueries(1, &qid);
                        glQueryCounter(qid, 0x8E28 /* GL_TIMESTAMP */);
                        GLuint64 qAvail = 0, qNs = 0;
                        glGetQueryObjectui64v(qid, GL_QUERY_RESULT_AVAILABLE, &qAvail);
                        glGetQueryObjectui64v(qid, GL_QUERY_RESULT, &qNs);
                        assert(qAvail == 1 && qNs > 0);
                        assert(glGetError() == GL_NO_ERROR);

                        printf("SIM_SHIM_PROBE_OK\n");
                    }
                    return 0;
                }
                ''')
            probe_bin = os.path.join(tmp, "sim_probe")
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc",
                "-target", "arm64-apple-ios17.0-simulator",
                "-DGLES_SILENCE_DEPRECATION=1",
                "-Wl,-rpath,@loader_path/fw",
                "-Wl,-rpath,@loader_path/custom_rpath",
                shim_sys, shim_gl,
                "-framework", "Foundation", "-framework", "OpenGLES",
                probe_src, "-o", probe_bin,
            ], check=True, capture_output=True, text=True)
            for b in (shim_sys, shim_gl, plug_dylib, probe_bin):
                subprocess.run(["codesign", "-f", "-s", "-", b], check=True, capture_output=True)

            r = subprocess.run(
                ["xcrun", "simctl", "spawn", udid, probe_bin],
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(r.returncode, 0, f"simctl spawn failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
            self.assertIn("SIM_SHIM_PROBE_OK", r.stdout)

    def test_opengl_bundle_registration(self):
        """OpenGL.m registers com.apple.opengl via CFBundleCreate so Godot 3 OS_OSX finds it."""
        import ctypes

        with open(os.path.join(ROOT, "shim", "overrides", "OpenGL.m"), encoding="utf-8") as f:
            opengl_src = f.read()
        self.assertIn("ShimRegisterOpenGLBundle", opengl_src)
        self.assertIn("com.apple.opengl", opengl_src)
        self.assertIn("CFBundleCreate", opengl_src)
        self.assertIn("CFBundleGetBundleWithIdentifier", opengl_src)

        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFURLCreateFromFileSystemRepresentation.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool]
        cf.CFURLCreateFromFileSystemRepresentation.restype = ctypes.c_void_p
        cf.CFBundleCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        cf.CFBundleCreate.restype = ctypes.c_void_p
        cf.CFBundleGetBundleWithIdentifier.argtypes = [ctypes.c_void_p]
        cf.CFBundleGetBundleWithIdentifier.restype = ctypes.c_void_p

        with tempfile.TemporaryDirectory() as tmp:
            fw_dir = os.path.join(tmp, "ShimTestGL.framework")
            os.makedirs(fw_dir, exist_ok=True)
            bid_str = f"com.test.synthetic.opengl.{os.getpid()}"
            with open(os.path.join(fw_dir, "Info.plist"), "wb") as f:
                plistlib.dump({
                    "CFBundleIdentifier": bid_str,
                    "CFBundleName": "ShimTestGL",
                    "CFBundlePackageType": "FMWK",
                    "CFBundleVersion": "1.0",
                }, f)
            bid_cf = cf.CFStringCreateWithCString(None, bid_str.encode("utf-8"), 0x08000100)
            self.assertIsNone(cf.CFBundleGetBundleWithIdentifier(bid_cf))
            url_cf = cf.CFURLCreateFromFileSystemRepresentation(None, fw_dir.encode("utf-8"), len(fw_dir.encode("utf-8")), True)
            bundle = cf.CFBundleCreate(None, url_cf)
            self.assertIsNotNone(bundle)
            self.assertEqual(cf.CFBundleGetBundleWithIdentifier(bid_cf), bundle)

    def test_monovm_appkit_hook_and_fna_simulator_pack_swap(self):
        hooks_path = os.path.join(ROOT, "shim", "overrides", "AppKit_RuntimeHooks.m")
        with open(hooks_path, encoding="utf-8") as f:
            hooks_src = f.read()
        for tok in (
            "libmonobdwgc",
            "libmonosgen",
            "libcoreclr",
            "MC_HOST_CONTROLS_MONO_AOT",
            "MC_SHIM_MONO_AOT_SET",
        ):
            self.assertIn(tok, hooks_src)

        fna_runner = os.path.expanduser("~/.maccontainer/runners/fna/FNAHost.app")
        shims_json = os.path.join(ROOT, "tools", "base_shims.json")
        if not os.path.isdir(fna_runner) or not os.path.isfile(shims_json):
            self.skipTest("FNAHost.app runner template or base_shims.json not present")

        from test_engine_inspector import make_minimal_pe64

        with tempfile.TemporaryDirectory() as tmp:
            win_dir = os.path.join(tmp, "MockFNAWin")
            os.makedirs(win_dir)
            for fn in ("MockFNA.exe", "FNA.dll"):
                with open(os.path.join(win_dir, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=True, il_only=True))

            out_dir = os.path.join(tmp, "PackedFNASim")
            res = pack_game.pack_game_api(
                win_dir,
                out_dir,
                shims_json=shims_json,
                simulator=True,
                no_xcode=True,
                repack_engine="fna",
                runner_dir=fna_runner,
            )
            self.assertEqual(res["manifest"]["repack"]["engine"], "fna")
            fw_dst = os.path.join(out_dir, "Mac", "Contents", "Frameworks")
            res_dst = os.path.join(out_dir, "Mac", "Contents", "Resources")
            self.assertTrue(os.path.isfile(os.path.join(out_dir, "Mac", "Contents", "MacOS", "FNAHost.dylib")))
            self.assertTrue(os.path.isfile(os.path.join(fw_dst, "libmonosgen-2.0.dylib")))
            self.assertTrue(os.path.isfile(os.path.join(fw_dst, "libSystem.Private.CoreLib.aot.dylib")))
            self.assertTrue(os.path.isfile(os.path.join(fw_dst, "libmono-component-marshal-ilgen.dylib")))
            self.assertFalse(os.path.exists(os.path.join(fw_dst, "libcoreclr.dylib")))
            self.assertFalse(os.path.exists(os.path.join(res_dst, "ios_runtime")))
            con_dll = os.path.join(res_dst, "mono_bcl", "System.Console.dll")
            self.assertTrue(os.path.isfile(con_dll))
            with open(con_dll, "rb") as f:
                self.assertNotIn(b"SystemNative_IsATty", f.read())

        import build_fna_runner
        mac_proc_dll = os.path.join(fna_runner, "Contents", "Resources", "mono_bcl", "System.Diagnostics.Process.dll")
        ios_proc_dll = os.path.join(fna_runner, "Contents", "Resources", "ios_runtime", "mono_bcl", "System.Diagnostics.Process.dll")
        self.assertTrue(os.path.isfile(mac_proc_dll))
        self.assertTrue(os.path.isfile(ios_proc_dll))
        with open(mac_proc_dll, "rb") as f:
            mac_proc_bytes = f.read()
        with open(ios_proc_dll, "rb") as f:
            proc_bytes = f.read()
        self.assertEqual(len(proc_bytes), len(mac_proc_bytes))
        self.assertNotEqual(proc_bytes, mac_proc_bytes)
        self.assertIn(b"SystemNative_Kill", proc_bytes)
        fo = build_fna_runner._find_method_il_offset(proc_bytes, "get_PlatformDoesNotSupportProcessStartAndKill")
        self.assertIsNotNone(fo)
        self.assertEqual(proc_bytes[fo : fo + 3], bytes([0x0A, 0x16, 0x2A]))

        with open(os.path.join(ROOT, "tools", "fna_host.m"), encoding="utf-8") as f:
            fna_host_src = f.read()
        for needle in ("mc_system_native_kill", "SystemNative_Kill", "SystemNative_ConfigureTerminalForChildProcess", "_exit(0)"):
            self.assertIn(needle, fna_host_src)

        gl_shim_path = os.path.join(ROOT, "shim", "overrides", "AppKit_OpenGL.m")
        with open(gl_shim_path, encoding="utf-8") as f:
            gl_src = f.read()
        self.assertIn("if (view && view == _view && _storageReady)", gl_src)

    def test_unified_display_scale_and_geometry_shims(self):
        appkit_path = os.path.join(ROOT, "shim", "overrides", "AppKit.m")
        cg_path = os.path.join(ROOT, "shim", "overrides", "CoreGraphics.m")
        gl_path = os.path.join(ROOT, "shim", "overrides", "AppKit_OpenGL.m")
        enh_path = os.path.join(ROOT, "shim", "overrides", "AppKit_MetalEnhancer.m")

        with open(appkit_path, encoding="utf-8") as f:
            appkit_src = f.read()
        with open(cg_path, encoding="utf-8") as f:
            cg_src = f.read()
        with open(gl_path, encoding="utf-8") as f:
            gl_src = f.read()
        with open(enh_path, encoding="utf-8") as f:
            enh_src = f.read()

        # AppKit virtual display model (>=720p logical floor, 1x/2x) + no clobbering of ShimSyncRootLayerGeometry
        self.assertIn("ShimComputeVirtualDisplay", appkit_src)
        self.assertIn("ph >= 1440", appkit_src)
        self.assertIn("fabs(hb.size.width - vf.width) > 1.0", appkit_src)
        self.assertIn('__attribute__((visibility("default"))) CGFloat ShimDisplayScale(void)', appkit_src)
        self.assertIn('__attribute__((visibility("default"))) CGRect ShimLogicalScreenBounds(void)', appkit_src)
        self.assertIn("- (CGFloat)_shimBackingScale", appkit_src)
        self.assertIn("ShimSyncRootLayerGeometry(YES, logicalBounds, w.contentView.layer, v);", appkit_src)
        self.assertNotIn("w.contentView.layer.frame = uikitBounds;", appkit_src)
        self.assertNotIn("_contentView.layer.frame = uikitBounds;", appkit_src)
        self.assertIn("gPressedMouseButtons", appkit_src)
        self.assertIn("+ (NSUInteger)pressedMouseButtons { return gPressedMouseButtons; }", appkit_src)
        self.assertIn("- (void)interpretKeyEvents:(NSArray<NSEvent *> *)eventArray", appkit_src)

        # MetalEnhancer targets physical native scale in ShimNativeSizeForLayer even under 1x virtual desktop
        self.assertIn("CGFloat cs = (snap.activeNativeScale > 0.1) ? snap.activeNativeScale :", enh_src)

        # CoreGraphics uses live display scale rather than hardcoded / 2
        self.assertIn("ShimCoreGraphicsDisplayScale()", cg_src)
        for line in cg_src.splitlines():
            if any(fn in line for fn in ("CGDisplayModeGetWidth(", "CGDisplayModeGetHeight(", "CGDisplayBounds(")):
                self.assertNotIn("/ 2", line, f"Hardcoded /2 scale remained in CoreGraphics.m: {line}")

        # OpenGL never uses unattached host.contentScaleFactor and maps virtual guest backing onto targetBounds
        self.assertIn("- (CGFloat)_expectedLayerScaleForView:", gl_src)
        self.assertIn("(v.frame.size.width * guestBackingScale) / targetBounds.size.width", gl_src)
        self.assertIn("ShimDisplayScale", gl_src)
        self.assertIn("fabs(expectedScale - _cachedLayerScale)", gl_src)
        self.assertNotIn("host.contentScaleFactor", gl_src)

        # Background gate covers Metal present(nil), EAGL flushBuffer, and UIApplicationWillTerminate
        bg_path = os.path.join(ROOT, "shim", "overrides", "AppKit_BackgroundGate.m")
        with open(bg_path, encoding="utf-8") as f:
            bg_src = f.read()
        self.assertIn("ShimBgGateWait(", bg_src)
        self.assertIn("if (!drawable) return;", enh_src)
        self.assertIn("ShimBgGateWait(\"Enhancer.nextDrawable\"", enh_src)
        self.assertIn("ShimBgGateWait(\"EAGL.flushBuffer\"", gl_src)
        self.assertIn("if (ShimBgGateIsBlocked()) return;\n            ShimPostApp(@\"NSApplicationWillTerminateNotification\"", appkit_src)

    def test_coreservices_uc_key_translate_keymap(self):
        cs_path = os.path.join(ROOT, "shim", "overrides", "CoreServices.m")
        self.assertTrue(os.path.isfile(cs_path))
        with tempfile.TemporaryDirectory() as tmp:
            dylib = os.path.join(tmp, "libTestCoreServices.dylib")
            subprocess.run(
                [
                    "xcrun", "clang", "-shared", "-fobjc-arc", "-Wall", "-Werror",
                    "-framework", "CoreFoundation", cs_path, "-o", dylib,
                ],
                check=True,
            )
            lib = ctypes.CDLL(dylib)
            lib.UCKeyTranslate.argtypes = [
                ctypes.c_void_p,
                ctypes.c_uint16,
                ctypes.c_uint16,
                ctypes.c_uint32,
                ctypes.c_uint32,
                ctypes.c_uint32,
                ctypes.POINTER(ctypes.c_uint32),
                ctypes.c_ulong,
                ctypes.POINTER(ctypes.c_ulong),
                ctypes.POINTER(ctypes.c_uint16),
            ]
            lib.UCKeyTranslate.restype = ctypes.c_int32

            def translate(vk, mod=0):
                dead = ctypes.c_uint32(1)
                actual = ctypes.c_ulong(0)
                buf = (ctypes.c_uint16 * 4)()
                rc = lib.UCKeyTranslate(None, vk, 3, mod, 40, 1, ctypes.byref(dead), 4, ctypes.byref(actual), buf)
                self.assertEqual(rc, 0)
                self.assertEqual(dead.value, 0)
                return actual.value, "".join(chr(buf[i]) for i in range(actual.value))

            for vk, expected in [
                (13, "w"), (0, "a"), (1, "s"), (2, "d"), (14, "e"),
                (18, "1"), (49, " "),
            ]:
                self.assertEqual(translate(vk, 0), (1, expected))
            self.assertEqual(translate(0, 0x02), (1, "A"))
            self.assertEqual(translate(123, 0), (0, ""))

            lib.Gestalt.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_int32)]
            lib.Gestalt.restype = ctypes.c_int16

            def gestalt(fourcc):
                val = ctypes.c_int32(-1)
                rc = lib.Gestalt(fourcc, ctypes.byref(val))
                return rc, val.value

            rc1, maj = gestalt(0x73797331)  # 'sys1'
            rc2, minor = gestalt(0x73797332)  # 'sys2'
            rc3, pat = gestalt(0x73797333)  # 'sys3'
            self.assertEqual((rc1, rc2, rc3), (0, 0, 0))
            self.assertGreaterEqual(maj, 11)
            self.assertGreater(maj * 10000 + minor * 100 + pat, 109999)
            self.assertEqual(gestalt(0x73797376), (0, 0x1090))  # 'sysv'
            self.assertEqual(gestalt(0x31323334), (-5551, 0))

    @unittest.skipUnless(sys.platform == "darwin" and platform.machine() == "arm64" and shutil.which("xcrun") and shutil.which("clang"), "Apple Silicon Xcode iOS Simulator required")
    def test_simulator_coreaudio_legacy_hal_and_sysconfig(self):
        udid = _find_or_boot_ios_simulator()
        if not udid:
            self.skipTest("No available iOS Simulator runtime found")
        r_sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], capture_output=True, text=True)
        if r_sdk.returncode != 0 or not os.path.isdir(r_sdk.stdout.strip()):
            self.skipTest("iphonesimulator SDK not installed")
        sdk = r_sdk.stdout.strip()
        with tempfile.TemporaryDirectory() as tmp:
            shim_ca = os.path.join(tmp, "libShim_CoreAudio.dylib")
            shim_sc = os.path.join(tmp, "libShim_SystemConfiguration.dylib")
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc", "-Wall", "-Werror",
                "-target", "arm64-apple-ios17.0-simulator", "-dynamiclib", "-O2",
                "-Wno-incompatible-library-redeclaration",
                "-install_name", "@loader_path/libShim_CoreAudio.dylib",
                "-framework", "Foundation", "-framework", "AVFoundation", "-framework", "CoreAudio",
                os.path.join(ROOT, "shim", "overrides", "CoreAudio.m"),
                "-o", shim_ca,
            ], check=True, capture_output=True, text=True)
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc", "-Wall", "-Werror",
                "-target", "arm64-apple-ios17.0-simulator", "-dynamiclib", "-O2",
                "-install_name", "@loader_path/libShim_SystemConfiguration.dylib",
                "-F" + sdk + "/System/Library/Frameworks",
                "-framework", "Foundation", "-framework", "UIKit",
                "-Wl,-reexport_framework,SystemConfiguration",
                os.path.join(ROOT, "shim", "overrides", "SystemConfiguration.m"),
                "-o", shim_sc,
            ], check=True, capture_output=True, text=True)

            probe_src = os.path.join(tmp, "probe_ca_sc.m")
            with open(probe_src, "w", encoding="utf-8") as f:
                f.write(r'''
                #import <Foundation/Foundation.h>
                #include <assert.h>
                #include <pthread.h>
                #include <stdint.h>
                #include <stdio.h>

                extern int32_t AudioHardwareGetPropertyInfo(uint32_t prop, uint32_t *outSize, Boolean *outWritable);
                extern int32_t AudioDeviceGetPropertyInfo(uint32_t dev, uint32_t ch, Boolean isIn, uint32_t prop, uint32_t *outSize, Boolean *outWritable);
                extern CFStringRef SCDynamicStoreCopyComputerName(void *store, CFStringEncoding *enc);
                extern CFStringRef SCDynamicStoreCopyLocalHostName(void *store);
                extern CFStringRef SCDynamicStoreCopyConsoleUser(void *store, uid_t *uid, gid_t *gid);

                static void *bg_worker(void *arg) {
                    (void)arg;
                    CFStringEncoding enc = 0;
                    CFStringRef cname = SCDynamicStoreCopyComputerName(NULL, &enc);
                    assert(cname != NULL && CFStringGetLength(cname) > 0 && enc == kCFStringEncodingUTF8);
                    CFRelease(cname);
                    CFStringRef lname = SCDynamicStoreCopyLocalHostName(NULL);
                    assert(lname != NULL && CFStringGetLength(lname) > 0);
                    CFRelease(lname);
                    uid_t u = 0; gid_t g = 0;
                    CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &u, &g);
                    assert(user != NULL && CFStringGetLength(user) > 0);
                    CFRelease(user);
                    return NULL;
                }

                int main(void) {
                    @autoreleasepool {
                        Boolean writable = true;
                        uint32_t sz = 0;
                        assert(AudioHardwareGetPropertyInfo(0x64657623u /* 'dev#' */, &sz, &writable) == 0);
                        assert(sz == 4 && writable == false);
                        assert(AudioHardwareGetPropertyInfo(0x6261643f /* 'bad?' */, NULL, NULL) == 0x77686F3F);
                        assert(AudioDeviceGetPropertyInfo(2, 0, false, 0x736C6179u /* 'slay' */, &sz, NULL) == 0);
                        assert(sz > 0);
                        assert(AudioDeviceGetPropertyInfo(2, 0, false, 0x6261643f /* 'bad?' */, NULL, NULL) == 0x77686F3F);

                        pthread_t th;
                        assert(pthread_create(&th, NULL, bg_worker, NULL) == 0);
                        pthread_join(th, NULL);
                        printf("SIM_CA_SC_OK\n");
                    }
                    return 0;
                }
                ''')
            probe_bin = os.path.join(tmp, "probe_ca_sc")
            subprocess.run([
                "xcrun", "-sdk", "iphonesimulator", "clang", "-fobjc-arc",
                "-target", "arm64-apple-ios17.0-simulator",
                shim_ca, shim_sc,
                "-framework", "Foundation", "-framework", "CoreAudio",
                probe_src, "-o", probe_bin,
            ], check=True, capture_output=True, text=True)
            for b in (shim_ca, shim_sc, probe_bin):
                subprocess.run(["codesign", "-f", "-s", "-", b], check=True, capture_output=True)
            r = subprocess.run(["xcrun", "simctl", "spawn", udid, probe_bin], capture_output=True, text=True, timeout=20)
            self.assertEqual(r.returncode, 0, f"simctl spawn failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
            self.assertIn("SIM_CA_SC_OK", r.stdout)


if __name__ == "__main__":
    unittest.main()
