# OpenEmbedded layer

This layer packages the Tailscale extension for OneKVM. It supports the
`wrynose` release and depends on OE-Core and the distro-owned `onekvm` layer,
which provides `onekvm-extension.bbclass`.

The local `tailscale` recipe and its init files are adapted from
[meta-networking](https://github.com/openembedded/meta-openembedded/tree/e720cf76b3437f106682805e21e9dfcd0558d6ea/meta-networking/recipes-connectivity/tailscale)
under the MIT license. This layer has priority 8, ahead of the pinned
networking layer at priority 5. Both client and extension recipes derive
their versions from their filenames.

The integrating distro must set `ONEKVM_COMPONENT_SRCREV`
to the same fixed component commit that supplies this layer. OneKVM release
builds derive that value from the distro component lock instead of storing a
self-referential commit in this recipe.

Tailscale 1.106.7 uses the checked Go module and license includes alongside
the recipe. The `tailscale` package contains both executables. The separate
`tailscaled` init-service package remains optional.
The extension version and its minimum runtime dependency follow the pinned
Tailscale version. The extension requires `tailscale >= 1.106.7-r0.onekvm1`.
The OneKVM package revision identifies the client with scoped state writes
and lets the marketplace upgrade older clients from the signed feed.

`.github/workflows/check-tailscale-version.yml` checks the latest stable
Tailscale release every day. When it changes, the workflow opens a pull
request that renames both recipes and updates the pinned source revision
and runtime dependency. It runs the OE `update_modules` task to refresh the
Go module and license metadata. The daily check leaves open update PRs
untouched. Review the generated changes before merging.

Tailscale 1.106.7 requires Go 1.27.4. The recipe uses the private
`onekvm-tailscale-go-native` 1.27.4 compiler and builds without cgo; the distro's
Go 1.26 provider remains available to other recipes. The compiler reuses
OE-Core's native Go installation recipe and is not a target runtime dependency.

Run `bitbake -c update_modules tailscale` after changing the upstream revision.
The task writes both includes next to the local client recipe.
