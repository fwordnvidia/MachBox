# MachBox Linking & Runtime Exceptions (GPLv3 Section 7 Additional Permissions)

Copyright (C) 2026 MachBox Contributors

The `container/` host application (`MacContainer.app` / `MachBox.ipa`) is licensed
under the **GNU General Public License, version 3 or (at your option) any later
version (`GPL-3.0-or-later`)** because it integrates or dynamically loads GPLv3
runtime components (including `willfaust/Madeira` when bundled or side-loaded).

Pursuant to Section 7 of the GNU General Public License, version 3, the copyright
holders of MachBox grant the following **additional permissions** for the
`container/` module and the combined `MachBox.ipa` binary package:

---

## 1. Unmodified Commercial Game Binary Exception

Permission is granted to link, memory-map, interpret, translate, or dynamically
load (`dlopen`) unmodified proprietary commercial game executables and middleware
libraries legally owned by the end user (including, without limitation, UnityPlayer,
FMOD / FMOD Studio, Mono / .NET assemblies, Steamworks SDK binaries, and Windows
PE executables/DLLs) within the single-process iOS sandbox address space of
`MacContainer.app`, and to distribute `MacContainer.app` / `MachBox.ipa` with
the runtime loaders (`libMachBoxShim.dylib`, built-in runners, and
`libMadeiraEngine.dylib`) designed to execute those unmodified user-supplied
game binaries, **without** triggering an obligation to release the source code
of such unmodified proprietary game binaries or commercial middleware under the GPL.

This exception applies strictly to unmodified third-party game assets and
middleware loaded at runtime by the user; any modifications to MachBox's own
container, shim, or Madeira integration code remain governed by their
respective open-source licenses.

---

## 2. Apple System & Shader Converter Exception

In alignment with the upstream **Madeira Converter Exception (version 1)**
(see `upstream/madeira/LICENSE-EXCEPTION.md` and
`MacContainer.app/LICENSES/LICENSE-EXCEPTION.md`), additional permission under
GPLv3 Section 7 is granted to link, distribute, and propagate `MacContainer.app`,
`libMachBoxShim.dylib`, and `libMadeiraEngine.dylib` combined with:

1. Apple iOS system frameworks and libraries supplied as part of Xcode / iOS SDK
   (including, without limitation, `Foundation`, `UIKit`, `Metal`, `MetalKit`,
   `CoreGraphics`, `QuartzCore`, `Security`, `GameController`, `AVFoundation`,
   `WebKit`, `CoreImage`, `System`, and `AppKit` equivalents); and
2. Apple's Metal Shader Converter (`libmetalirconverter.dylib`) runtime library
   and its associated shader-translation components when bundled with Madeira.

You do not need to provide the source code for those Apple system frameworks or
the Metal Shader Converter runtime library when conveying binaries under this
permission. If you modify MachBox files covered by this exception, you may
extend this exception to your version of those files, or remove the exception if
you distribute a modified version without it.
