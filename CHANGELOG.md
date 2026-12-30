# Changelog

## 2026-12-30
- Removed the built-in bot module (`game_bot`, including vBot and CaveBot configs) so client rebuilds no longer ship automation.
- Synced published Solo Rune client fixes: stats bars show `0/0` when max is 0, language picker heading font, `Services.status` login URL, hidden boosted-creature panel, and Solo Rune shop/market/runekeg UI fixes.

## 2026-02-04
- Added OTML alias resolution so `.otui` files can declare variables (e.g. `&primaryColor`) and reference them as `$primaryColor`, improving theme consistency and readability.

## 05-12-2023
### Breaking API Changes
- `UIWidget` property `qr-code` & `qr-code-border` replaced with `UIQrCode` properties `code` & `code-border`
- `image-source-base64` replaced with `image-source: base64:/path/to/image`
- `#include "shadermanager.h"` moved to `#include <framework/graphics/shadermanager.h>`
