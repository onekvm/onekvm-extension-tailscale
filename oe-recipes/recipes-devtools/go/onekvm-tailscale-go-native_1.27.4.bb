# Reuse OE's verified native compiler unpack/install implementation.
require recipes-devtools/go/go-binary-native_1.26.4.bb

SUMMARY = "Recipe-private Go compiler for Tailscale"
# Avoid selecting this compiler as the distribution-wide go-native provider.
PROVIDES = ""
SRC_URI[go_linux_amd64.sha256sum] = "7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840"
SRC_URI[go_linux_arm64.sha256sum] = "3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92"
SRC_URI[go_linux_ppc64le.sha256sum] = "f508314644fa6f466d1935f8a34f01e7980092a4730bfb9d7fa3ffde81910d20"
