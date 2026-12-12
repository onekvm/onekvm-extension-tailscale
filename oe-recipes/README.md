# OpenEmbedded layer

This layer packages the Tailscale extension for OneKVM. It supports the
`wrynose` release and depends on OE-Core, `meta-networking`, and the
distro-owned `onekvm` layer, which provides `onekvm-extension.bbclass`.

The extension package directly depends on the `tailscale` package provided by
`meta-networking`. The integrating distro must set `ONEKVM_COMPONENT_SRCREV`
to the same fixed component commit that supplies this layer. OneKVM release
builds derive that value from the distro component lock instead of storing a
self-referential commit in this recipe.

The append to the pinned `tailscale_1.94.2.bb` provider updates the client to
Tailscale 1.106.5, with its own checked module and license includes. It retains
the upstream package split: the extension depends on `tailscale`, while the
separate `tailscaled` init-service package remains optional.
The extension version and its minimum runtime dependency follow the pinned
Tailscale version. The extension requires `tailscale >= 1.106.5-r0.onekvm1`.
The OneKVM package revision identifies the client with scoped state writes
and lets the marketplace upgrade older clients from the signed feed.

`.github/workflows/check-tailscale-version.yml` checks the latest stable
Tailscale release every day. When it changes, the workflow opens a pull
request that updates the pinned source revision and all version fields. Review
the generated Go module and license metadata before merging.

Tailscale 1.106.5 requires Go 1.27.4. The recipe uses the private
`onekvm-tailscale-go-native` 1.27.4 compiler and builds without cgo; the distro's
Go 1.26 provider remains available to other recipes. The compiler reuses
OE-Core's native Go installation recipe and is not a target runtime dependency.

Run `bitbake -c update_modules tailscale` after changing the upstream revision.
The append directs generated metadata into this component's recipe directory,
so the pinned `meta-networking` checkout is not modified.
