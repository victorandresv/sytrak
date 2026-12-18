The RyubingCC core is built from and bundles:

- Ryubing (https://git.ryujinx.app/projects/Ryubing), a fork of Ryujinx, MIT License. Source: the `Switch/ryubing`
  submodule, unmodified. The library that runs it without a window is in `Switch/embed`.
- The .NET runtime (https://github.com/dotnet/runtime), MIT License.
- MoltenVK (https://github.com/KhronosGroup/MoltenVK), Apache License 2.0.
- FFmpeg (https://ffmpeg.org), libavcodec and libavutil, LGPL, from Ryubing's dependency package.
- Brotli (https://github.com/google/brotli), MIT License.

It ships no Nintendo code, keys or firmware: those must come from the user's own console.

## .NET runtime license (MIT)

Copyright (c) .NET Foundation and Contributors

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
