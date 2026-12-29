# Third-party components

NiseCapture builds its USB helper locally using the inputs below. Supply these
files separately and only if you have permission to use them. The build does
not download dependencies. Keep the generated app and its helper for personal
use. Do not redistribute them.

## cc3dsfs

[cc3dsfs, revision `6c03925`](https://github.com/Lorenzooone/cc3dsfs/tree/6c039255a32970ac77b16ae5d8ef52d44464ede5)
by Lorenzooone, © 2024. See the
[MIT license](https://github.com/Lorenzooone/cc3dsfs/blob/6c039255a32970ac77b16ae5d8ef52d44464ede5/LICENSE).

The local build uses the original 3DS RGB565 path from the Optimize USB
communications module, its headers and the utilities. It excludes the GUI,
other devices and EEPROM operations. The helper checks the user's product
key against the connected device. NiseCapture implements USB streaming and
frame assembly. The RGB565 decoder follows the layout documented by the
upstream acquisition and conversion code. Tests compare synthetic frames
against the upstream reference converter.

## Board files

cc3dsfs lists separate terms for its [binary files](https://github.com/Lorenzooone/cc3dsfs/blob/6c039255a32970ac77b16ae5d8ef52d44464ede5/other%20licenses/bin_files.txt).
The Optimize FX2 firmware and FPGA configuration are credited there to
Tanishige Ryu. They are outside the MIT license. The locally built helper
contains board data from your own copy of cc3dsfs. These data files and
the helper are excluded from this repository.

## libusb

[libusb 1.0.29](https://github.com/libusb/libusb/releases/tag/v1.0.29)
is compiled from the official release archive and dynamically linked under
the [LGPL v2.1 or later](https://github.com/libusb/libusb/blob/v1.0.29/COPYING).
Retain the original source archive to rebuild or replace the shared library.

The build places this notice and the upstream license and attribution files
in `NiseCapture.app/Contents/Resources/notices/`.
