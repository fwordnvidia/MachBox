import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path

import macho
import stub_emitter


@unittest.skipUnless(platform.system() == "Darwin" and platform.machine() == "arm64", "needs macOS arm64 runtime")
class StubEmitterTests(unittest.TestCase):
    def test_emits_stub_dylib_with_funcs_data_strings_objc_and_reexports(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            super_m = td / "super.m"
            super_dylib = td / "libSuper.dylib"
            super_m.write_text(
                '#import <Foundation/Foundation.h>\n'
                '#import <objc/runtime.h>\n'
                'static id MCStubIMP(id self, SEL _cmd, ...) { return @"STUB_CALLED"; }\n'
                'static id MCStubInitIMP(id self, SEL _cmd, ...) { return self; }\n'
                'static BOOL MCStubResolve(Class c, SEL s, BOOL meta) {\n'
                '    BOOL isInit = !meta && [NSStringFromSelector(s) hasPrefix:@"init"];\n'
                '    class_addMethod(meta ? object_getClass(c) : c, s, (IMP)(isInit ? MCStubInitIMP : MCStubIMP), "@@:");\n'
                '    return YES;\n'
                '}\n'
                '__attribute__((visibility("default"))) @interface MCStubObject : NSObject @end\n'
                '@implementation MCStubObject\n'
                '+ (BOOL)resolveInstanceMethod:(SEL)sel { return [super resolveInstanceMethod:sel] || MCStubResolve(self, sel, NO); }\n'
                '+ (BOOL)resolveClassMethod:(SEL)sel { return [super resolveClassMethod:sel] || MCStubResolve(self, sel, YES); }\n'
                '@end\n'
                '__attribute__((visibility("default"))) int super_reexported_fn(void) { return 77; }\n'
            )
            subprocess.run([
                "clang", "-arch", "arm64", "-fobjc-arc", "-dynamiclib", "-framework", "Foundation",
                "-install_name", "@loader_path/libSuper.dylib", str(super_m), "-o", str(super_dylib),
            ], check=True)
            subprocess.run(["codesign", "-f", "-s", "-", str(super_dylib)], check=True)

            stub_dylib = td / "libTestStub.dylib"
            stub_emitter.emit_stub_dylib(
                stub_dylib,
                install_name="@loader_path/libTestStub.dylib",
                reexports=["@loader_path/libSuper.dylib"],
                functions=["_stub_alpha", "_stub_beta"],
                data_symbols=["_stub_global_buf"],
                string_constants=["_kStubNotificationName"],
                objc_classes=["_OBJC_CLASS_$_StubCustomWidget"],
                rpaths=["@loader_path"],
                platform="macos",
                objc_super_lib="@loader_path/libSuper.dylib",
                objc_super_class="MCStubObject",
            )
            subprocess.run(["codesign", "-f", "-s", "-", str(stub_dylib)], check=True)
            subprocess.run(["codesign", "-vvvv", "--strict", str(stub_dylib)], check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            exports = macho.get_exported_symbols(stub_dylib)
            self.assertEqual(exports, {
                "_stub_alpha",
                "_stub_beta",
                "_stub_global_buf",
                "_kStubNotificationName",
                "_OBJC_CLASS_$_StubCustomWidget",
                "_OBJC_METACLASS_$_StubCustomWidget",
            })

            otool_l = subprocess.check_output(["otool", "-L", str(stub_dylib)], text=True)
            self.assertIn("@loader_path/libSuper.dylib", otool_l)
            self.assertIn("reexport", otool_l)

            host_m = td / "host.m"
            host_bin = td / "host"
            host_m.write_text(
                '#import <Foundation/Foundation.h>\n'
                '#import <dlfcn.h>\n'
                'int main(int argc, char **argv) {\n'
                '    void *h = dlopen(argv[1], RTLD_NOW);\n'
                '    if (!h) { fprintf(stderr, "dlopen: %s\\n", dlerror()); return 1; }\n'
                '    void *(*fa)(void) = dlsym(h, "stub_alpha");\n'
                '    void *(*fb)(void) = dlsym(h, "stub_beta");\n'
                '    if (!fa || !fb || fa() != NULL || fb() != NULL) return 2;\n'
                '    int (*rf)(void) = dlsym(h, "super_reexported_fn");\n'
                '    if (!rf || rf() != 77) return 3;\n'
                '    char *buf = dlsym(h, "stub_global_buf");\n'
                '    if (!buf) return 4;\n'
                '    for (int i = 0; i < 64; i++) if (buf[i] != 0) return 4;\n'
                '    void **kptr = (void **)dlsym(h, "kStubNotificationName");\n'
                '    NSString *ks = kptr ? (__bridge NSString *)(*kptr) : nil;\n'
                '    if (!ks || ![ks isEqualToString:@"kStubNotificationName"]) return 5;\n'
                '    Class cls = NSClassFromString(@"StubCustomWidget");\n'
                '    if (!cls) return 6;\n'
                '    id obj = [[cls alloc] init];\n'
                '#pragma clang diagnostic push\n'
                '#pragma clang diagnostic ignored "-Warc-performSelector-leaks"\n'
                '    id r1 = [obj performSelector:NSSelectorFromString(@"unimplementedMethod:") withObject:nil];\n'
                '    id r2 = [cls performSelector:NSSelectorFromString(@"unimplementedClassMethod")];\n'
                '#pragma clang diagnostic pop\n'
                '    if (![r1 isEqual:@"STUB_CALLED"] || ![r2 isEqual:@"STUB_CALLED"]) return 7;\n'
                '    return 0;\n'
                '}\n'
            )
            subprocess.run(["clang", "-arch", "arm64", "-fobjc-arc", "-framework", "Foundation",
                            str(host_m), "-o", str(host_bin)], check=True)
            res = subprocess.run([str(host_bin), str(stub_dylib)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"host failed: {res.stderr}")

    def test_pure_reexport_empty_stub(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            p = td / "libEmptyReexport.dylib"
            stub_emitter.emit_stub_dylib(
                p,
                install_name="@rpath/libGameShim_Cocoa.dylib",
                reexports=["@executable_path/Frameworks/libShim_AppKit.dylib"],
                platform="ios",
            )
            deps = macho.get_dependents(p)
            self.assertIn("@executable_path/Frameworks/libShim_AppKit.dylib", deps)
            subprocess.run(["codesign", "-f", "-s", "-", str(p)], check=True)
            subprocess.run(["codesign", "-vvvv", "--strict", str(p)], check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    unittest.main()
