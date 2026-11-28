# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

RUST_MIN_VER="1.95.0"

CRATES=""

declare -A GIT_CRATES=(
	[craft-aaf]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/aaf'
	[craft-aep]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/aep'
	[craft-audio]='https://github.com/storytold/craft-libs;30596f73c5ef851ba3dad9cf145669f391e2eb0d;craft-libs-%commit%/crates/audio'
	[craft-audio]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/audio'
	[craft-cfb]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/cfb'
	[craft-cms]='https://github.com/storytold/craft-libs;58964adec11197594d9b6b79a94ae6232221211a;craft-libs-%commit%/crates/cms'
	[craft-codepage]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/codepage'
	[craft-color]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/color'
	[craft-doc]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/doc'
	[craft-docpath]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/docpath'
	[craft-dpx]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/dpx'
	[craft-dpx]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/dpx'
	[craft-ecproj-format]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/ecproj-format'
	[craft-eps]='https://github.com/storytold/craft-libs;068e079c7be4b100a8a6b305b31ac881e069727e;craft-libs-%commit%/crates/eps'
	[craft-exr]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/exr'
	[craft-exr]='https://github.com/storytold/craft-libs;3b8e426a260695af840a2cd79a064d40778f939e;craft-libs-%commit%/crates/exr'
	[craft-fonts-build]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/fonts-build'
	[craft-frame]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/frame'
	[craft-gif]='https://github.com/storytold/craft-libs;ba25ccd233934d1b2f74e3c0f235168bf5f13ef3;craft-libs-%commit%/crates/gif'
	[craft-hdr]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/hdr'
	[craft-i18n]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/i18n'
	[craft-jpeg]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/jpeg'
	[craft-jsonrpc]='https://github.com/storytold/craft-libs;bc186ca719958fcce3b6ee24794277eabed14609;craft-libs-%commit%/crates/jsonrpc'
	[craft-lottie]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/lottie'
	[craft-media-source]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/media-source'
	[craft-media]='https://github.com/storytold/craft-libs;30596f73c5ef851ba3dad9cf145669f391e2eb0d;craft-libs-%commit%/crates/media'
	[craft-media]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/media'
	[craft-mesh]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/mesh'
	[craft-mime]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/mime'
	[craft-pcraft-format]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/pcraft-format'
	[craft-pdf]='https://github.com/storytold/craft-libs;068e079c7be4b100a8a6b305b31ac881e069727e;craft-libs-%commit%/crates/pdf'
	[craft-ps]='https://github.com/storytold/craft-libs;068e079c7be4b100a8a6b305b31ac881e069727e;craft-libs-%commit%/crates/ps'
	[craft-psd]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/psd'
	[craft-psd]='https://github.com/storytold/craft-libs;53198114310dbc2b41e18e4eaf2fd83e69964189;craft-libs-%commit%/crates/psd'
	[craft-quit]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/quit'
	[craft-raw]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/raw'
	[craft-sniff]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/sniff'
	[craft-svg]='https://github.com/storytold/craft-libs;3dff4793f1a5bd1f99a4fe3280d48f515158dff3;craft-libs-%commit%/crates/svg'
	[craft-tga]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/tga'
	[craft-tiff]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/tiff'
	[craft-time]='https://github.com/storytold/craft-libs;0d6dd8bed815b8366869a800d2bf22588ca62dcb;craft-libs-%commit%/crates/time'
	[craft-time]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/time'
	[craft-timeline]='https://github.com/storytold/craft-libs;0d6dd8bed815b8366869a800d2bf22588ca62dcb;craft-libs-%commit%/crates/timeline'
	[craft-timeline]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/timeline'
	[craft-ui]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/ui'
	[craft-update]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/update'
	[craft-vectorcraft-format]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/vectorcraft-format'
	[craft-video]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/video'
	[craft-webp]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/webp'
	[craft-xml]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/xml'
	[craft-xml]='https://github.com/storytold/craft-libs;3dff4793f1a5bd1f99a4fe3280d48f515158dff3;craft-libs-%commit%/crates/xml'
	[craft-y4m]='https://github.com/storytold/craft-libs;33be35625e252cc4f06aa375b3b428521faea37d;craft-libs-%commit%/crates/y4m'
	[craft-zip]='https://github.com/storytold/craft-libs;5a7a63a21dd03dd1a2bc6c308a3a6ce818caae87;craft-libs-%commit%/crates/zip'
	[ecolor]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/ecolor'
	[eframe]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/eframe'
	[egui-wgpu]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui-wgpu'
	[egui-winit]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui-winit'
	[egui]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui'
	[egui_extras]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui_extras'
	[egui_glow]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui_glow'
	[egui_kittest]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/egui_kittest'
	[emath]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/emath'
	[epaint]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/epaint'
	[epaint_default_fonts]='https://github.com/storytold/egui;6d518fc799681571963842f95b55a6b68431b15a;egui-%commit%/crates/epaint_default_fonts'
	[filmcraft-bitstream]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/bitstream'
	[filmcraft-cfb]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/cfb'
	[filmcraft-codecs]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/codecs'
	[filmcraft-color]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/color'
	[filmcraft-dng]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/dng'
	[filmcraft-frame]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/frame'
	[filmcraft-geom]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/geom'
	[filmcraft-interchange]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/interchange'
	[filmcraft-isobmff]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/isobmff'
	[filmcraft-matroska]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/matroska'
	[filmcraft-media]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/media'
	[filmcraft-project]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/project'
	[filmcraft-time]='https://github.com/storytold/filmcraft;e7345f6e04a9bb921c2613a6aa92d162edf39b3b;filmcraft-%commit%/crates/time'
	[hayro-jbig2]='https://github.com/storytold/craft-libs;068e079c7be4b100a8a6b305b31ac881e069727e;craft-libs-%commit%/vendor/hayro-jbig2'
	[hayro-syntax]='https://github.com/storytold/craft-libs;068e079c7be4b100a8a6b305b31ac881e069727e;craft-libs-%commit%/vendor/hayro-syntax'
	[vectorcraft-geom]='https://github.com/storytold/vectorcraft;6b3a6b8788ebcb420d69449199cbdf323888d27e;vectorcraft-%commit%/crates/geom'
	[vectorcraft-pathops]='https://github.com/storytold/vectorcraft;6b3a6b8788ebcb420d69449199cbdf323888d27e;vectorcraft-%commit%/crates/pathops'
	[winit]='https://github.com/storytold/winit;a517b3846ee8457d84ee4975110bfda6797c44dc;winit-%commit%'
)

inherit cargo mndz-cargo desktop xdg

DESCRIPTION="Open-source native visual effects compositor"
HOMEPAGE="https://getartcraft.com/apps/effectcraft https://github.com/storytold/effectcraft"
SRC_URI="https://github.com/storytold/effectcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
SRC_URI+=" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/effectcraft-${PV}/effectcraft-${PV}-crates.tar.xz"
SRC_URI+=" ${CARGO_CRATE_URIS}"

LICENSE="|| ( MIT Apache-2.0 )"
# Dependent crate licenses
LICENSE+="
	Apache-2.0 BSD-2 BSD Boost-1.0 CDLA-Permissive-2.0 ISC MIT MPL-2.0
	UoI-NCSA Unicode-3.0 ZLIB
"
SLOT="0"
KEYWORDS="-* ~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~s390 ~sparc ~x86"
IUSE="+gui +cli +portal +X +wayland test"
REQUIRED_USE="|| ( gui cli ) gui? ( || ( X wayland ) )"
RESTRICT="!test? ( test )"

# gui still needs xdg-open. The CLI links the GPU stack.
# v0.7.0 does not expose whisper, neural-voices, vaapi, or nvenc features.
DEPEND="
	gui? (
		media-libs/alsa-lib
	)
"
RDEPEND="
	media-libs/libglvnd
	media-libs/vulkan-loader
	gui? (
		media-libs/alsa-lib
		sys-apps/dbus
		x11-misc/xdg-utils
		x11-libs/libxkbcommon
		portal? ( sys-apps/xdg-desktop-portal )
		!portal? ( gnome-extra/zenity )
	)
	X? (
		x11-libs/libX11
		x11-libs/libXcursor
		x11-libs/libXi
		x11-libs/libXrandr
		x11-libs/libxkbcommon[X]
	)
	wayland? (
		dev-libs/wayland
	)
"

src_prepare() {
	default
	mndz-cargo_rewrite_patch_git_pins
}

src_compile() {
	local -a pkgs=()
	use gui && pkgs+=( -p effectcraft )
	use cli && pkgs+=( -p effectcraft-cli )
	cargo_src_compile "${pkgs[@]}"
}

src_test() {
	# cargo_src_test would forward a package selection and drop the library crates.
	cargo_src_test --workspace --exclude effectcraft-web --exclude xtask
}

src_install() {
	# cargo install rejects -p. src_compile already built the selected bins.
	use gui && dobin "$(cargo_target_dir)/effectcraft"
	use cli && dobin "$(cargo_target_dir)/effectcraft-cli"

	use gui && QA_FLAGS_IGNORED+=" usr/bin/effectcraft"
	use cli && QA_FLAGS_IGNORED+=" usr/bin/effectcraft-cli"

	if use gui; then
		domenu packaging/linux/ai.storyteller.effectcraft.desktop
		insinto /usr/share/mime/packages
		newins packaging/linux/ai.storyteller.effectcraft.mime.xml \
			ai.storyteller.effectcraft.xml

		local rel_date
		if [[ -n ${SOURCE_DATE_EPOCH} ]]; then
			rel_date=$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%d) || die
		else
			rel_date=$(date -u +%Y-%m-%d) || die
		fi
		sed -e "s/@VERSION@/${PV}/g" -e "s/@DATE@/${rel_date}/g" \
			packaging/linux/ai.storyteller.effectcraft.metainfo.xml.in \
			> "${T}"/ai.storyteller.effectcraft.metainfo.xml || die
		insinto /usr/share/metainfo
		doins "${T}"/ai.storyteller.effectcraft.metainfo.xml

		local sz
		for sz in 16 24 32 48 64 128 256 512; do
			doicon -s "${sz}" \
				"assets/app-icon/hicolor/${sz}x${sz}/apps/ai.storyteller.effectcraft.png"
		done
		if [[ -f assets/app-icon/hicolor/scalable/apps/ai.storyteller.effectcraft.svg ]]; then
			doicon -s scalable \
				assets/app-icon/hicolor/scalable/apps/ai.storyteller.effectcraft.svg
		fi
	fi
}
