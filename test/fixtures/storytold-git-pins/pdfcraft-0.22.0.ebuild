# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

RUST_MIN_VER="1.95.0"

CRATES="
"

declare -A GIT_CRATES=(
	[craft-cfb]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/cfb'
	[craft-cms]='https://github.com/storytold/craft-libs;8503f24cb845268f47f97e829491114fe9ad1bfa;craft-libs-%commit%/crates/cms'
	[craft-cms]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/cms'
	[craft-codepage]='https://github.com/storytold/craft-libs;1546550b0d4b79b8156a1fefaac8b3b317a4aee0;craft-libs-%commit%/crates/codepage'
	[craft-codepage]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/codepage'
	[craft-csv]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/csv'
	[craft-dds]='https://github.com/storytold/craft-libs;a7c6c9d61c6b36f4aec55b044f257340083fd571;craft-libs-%commit%/crates/dds'
	[craft-docpath]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/docpath'
	[craft-docx]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/docx'
	[craft-drawingml]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/drawingml'
	[craft-drawingml]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/drawingml'
	[craft-flow]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/flow'
	[craft-flow]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/flow'
	[craft-fonts-build]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/fonts-build'
	[craft-html]='https://github.com/storytold/craft-libs;1546550b0d4b79b8156a1fefaac8b3b317a4aee0;craft-libs-%commit%/crates/html'
	[craft-html]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/html'
	[craft-i18n]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/i18n'
	[craft-image-codecs]='https://github.com/storytold/craft-libs;a7c6c9d61c6b36f4aec55b044f257340083fd571;craft-libs-%commit%/crates/image-codecs'
	[craft-jpeg]='https://github.com/storytold/craft-libs;a7c6c9d61c6b36f4aec55b044f257340083fd571;craft-libs-%commit%/crates/jpeg'
	[craft-jpeg]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/jpeg'
	[craft-jsonrpc]='https://github.com/storytold/craft-libs;fbb2d4b299d87191a79444c6e4e02d69d9325059;craft-libs-%commit%/crates/jsonrpc'
	[craft-keymap]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/keymap'
	[craft-markdown]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/markdown'
	[craft-math]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/math'
	[craft-math]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/math'
	[craft-mcp-server]='https://github.com/storytold/craft-libs;fbb2d4b299d87191a79444c6e4e02d69d9325059;craft-libs-%commit%/crates/mcp-server'
	[craft-menu]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/menu'
	[craft-metadata]='https://github.com/storytold/craft-libs;a7c6c9d61c6b36f4aec55b044f257340083fd571;craft-libs-%commit%/crates/metadata'
	[craft-metafile]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/metafile'
	[craft-mime]='https://github.com/storytold/craft-libs;1546550b0d4b79b8156a1fefaac8b3b317a4aee0;craft-libs-%commit%/crates/mime'
	[craft-mime]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/mime'
	[craft-offcrypto]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/offcrypto'
	[craft-opc]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/opc'
	[craft-opc]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/opc'
	[craft-pdf]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/crates/pdf'
	[craft-pkcs7]='https://github.com/storytold/craft-libs;bc4aae37bb219049596327fca971046dab0b78be;craft-libs-%commit%/crates/pkcs7'
	[craft-pptx]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/pptx'
	[craft-prc]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/prc'
	[craft-print]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/print'
	[craft-quit]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/quit'
	[craft-rtf]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/rtf'
	[craft-stream-codecs]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/crates/stream-codecs'
	[craft-tiff]='https://github.com/storytold/craft-libs;a7c6c9d61c6b36f4aec55b044f257340083fd571;craft-libs-%commit%/crates/tiff'
	[craft-tiff]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/tiff'
	[craft-ui]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/ui'
	[craft-update]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/update'
	[craft-web-api]='https://github.com/storytold/craft-libs;fd5e2feff6ea25bed371a99cc732b3968d621505;craft-libs-%commit%/crates/web-api'
	[craft-web-host]='https://github.com/storytold/craft-libs;fd5e2feff6ea25bed371a99cc732b3968d621505;craft-libs-%commit%/crates/web-host'
	[craft-winprint-gdi]='https://github.com/storytold/winprint.rs;64e7afd4d1483512385012c340ecaaaf0f3beb7f;winprint.rs-%commit%/crates/gdi'
	[craft-wordmodel]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/wordmodel'
	[craft-wordmodel]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/wordmodel'
	[craft-xfa]='https://github.com/storytold/craft-libs;23acc704933a9a5619a5cd1cddc9bb1fb5a9b2d3;craft-libs-%commit%/crates/xfa'
	[craft-xfdf]='https://github.com/storytold/craft-libs;1546550b0d4b79b8156a1fefaac8b3b317a4aee0;craft-libs-%commit%/crates/xfdf'
	[craft-xml]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/xml'
	[craft-xml]='https://github.com/storytold/craft-libs;1546550b0d4b79b8156a1fefaac8b3b317a4aee0;craft-libs-%commit%/crates/xml'
	[craft-xml]='https://github.com/storytold/craft-libs;23acc704933a9a5619a5cd1cddc9bb1fb5a9b2d3;craft-libs-%commit%/crates/xml'
	[craft-xml]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/xml'
	[craft-xml]='https://github.com/storytold/craft-libs;fbb3f47f7ae712192586984af11ca8f6c0f64d33;craft-libs-%commit%/crates/xml'
	[craft-zip]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/zip'
	[craft-zip]='https://github.com/storytold/craft-libs;b8eaa8e2f3561f9fa27fcf3b7f67ce915e93caa3;craft-libs-%commit%/crates/zip'
	[craft-zip]='https://github.com/storytold/craft-libs;e2dc681a3ad8a47038da2f11ddd2c5e1c0454991;craft-libs-%commit%/crates/zip'
	[ecolor]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/ecolor'
	[eframe]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/eframe'
	[egui-wgpu]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui-wgpu'
	[egui-winit]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui-winit'
	[egui]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui'
	[egui_extras]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui_extras'
	[egui_glow]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui_glow'
	[egui_kittest]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/egui_kittest'
	[emath]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/emath'
	[epaint]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/epaint'
	[epaint_default_fonts]='https://github.com/storytold/egui;725a39fca940f77149ffbb9c58eef405a16997bc;egui-%commit%/crates/epaint_default_fonts'
	[hayro-cmap]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/vendor/hayro-cmap'
	[hayro-interpret]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/vendor/hayro-interpret'
	[hayro-jbig2]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/vendor/hayro-jbig2'
	[hayro-postscript]='https://github.com/storytold/craft-libs;e7873217287876f76a045550369c90a541693c33;craft-libs-%commit%/vendor/hayro-postscript'
	[hayro-syntax]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/vendor/hayro-syntax'
	[hayro]='https://github.com/storytold/craft-libs;9eb02be84f21898e247daeb2af5827c9fe85a3a0;craft-libs-%commit%/vendor/hayro'
	[winit]='https://github.com/storytold/winit;a517b3846ee8457d84ee4975110bfda6797c44dc;winit-%commit%'
	[winprint]='https://github.com/storytold/winprint.rs;5f80b9baf6b58937c401656634e42d33f00ddf49;winprint.rs-%commit%'
	[winprint]='https://github.com/storytold/winprint.rs;72951d7455ebcab569fbd9386c513d3d9f53fb02;winprint.rs-%commit%'
)

inherit cargo mndz-cargo desktop xdg

DESCRIPTION="Open-source native PDF tool"
HOMEPAGE="https://getartcraft.com/apps/pdfcraft https://github.com/storytold/pdfcraft"
SRC_URI="https://github.com/storytold/pdfcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
SRC_URI+=" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/pdfcraft-${PV}/pdfcraft-${PV}-crates.tar.xz"
SRC_URI+=" ${CARGO_CRATE_URIS}"

LICENSE="|| ( MIT Apache-2.0 )"
# Dependent crate licenses
LICENSE+="
	Apache-2.0 BSD-2 BSD Boost-1.0 CDLA-Permissive-2.0 IJG ISC MIT
	Unicode-3.0 ZLIB
"
# assets/fonts and craft-fonts are OFL-1.1. assets/icons embeds Lucide (ISC).
# vendor/hayro-interpret embeds a CC0 ICC profile and PDFium Foxit fonts (BSD).
LICENSE+="OFL-1.1 ISC CC0-1.0 BSD"
SLOT="0"
KEYWORDS="-* ~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~s390 ~sparc ~x86"
IUSE="+gui +cli +portal +X +wayland test cups"
REQUIRED_USE="|| ( gui cli ) gui? ( || ( X wayland ) )"
RESTRICT="!test? ( test )"

# gui still needs xdg-open.
BDEPEND="
	dev-build/cmake
	dev-lang/nasm
	media-fonts/craft-fonts:=
"
RDEPEND="
	cups? ( net-print/cups )
	gui? (
		sys-apps/dbus
		x11-misc/xdg-utils
		media-libs/libglvnd
		media-libs/vulkan-loader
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
	export CRAFT_FONTS_DIR=/usr/share/craft-fonts
	export CRAFT_FONTS_REQUIRED=1
	local -a pkgs=()
	use gui && pkgs+=( -p pdfcraft )
	use cli && pkgs+=( -p pdfcraft-cli )
	cargo_src_compile "${pkgs[@]}"
}

src_test() {
	# cargo_src_test would forward a package selection and drop the library crates.
	cargo_src_test --workspace --exclude pdfcraft-web --exclude xtask
}

src_install() {
	# cargo install rejects -p. src_compile already built the selected bins.
	use gui && dobin "$(cargo_target_dir)/pdfcraft"
	use cli && dobin "$(cargo_target_dir)/pdfcraft-cli"

	use gui && QA_FLAGS_IGNORED+=" usr/bin/pdfcraft"
	use cli && QA_FLAGS_IGNORED+=" usr/bin/pdfcraft-cli"

	if use gui; then
		domenu packaging/linux/ai.storyteller.pdfcraft.desktop
		insinto /usr/share/mime/packages
		newins packaging/linux/ai.storyteller.pdfcraft.mime.xml \
			ai.storyteller.pdfcraft.xml

		local rel_date
		if [[ -n ${SOURCE_DATE_EPOCH} ]]; then
			rel_date=$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%d) || die
		else
			rel_date=$(date -u +%Y-%m-%d) || die
		fi
		sed -e "s/@VERSION@/${PV}/g" -e "s/@DATE@/${rel_date}/g" \
			packaging/linux/ai.storyteller.pdfcraft.metainfo.xml.in \
			> "${T}"/ai.storyteller.pdfcraft.metainfo.xml || die
		insinto /usr/share/metainfo
		doins "${T}"/ai.storyteller.pdfcraft.metainfo.xml

		local sz
		for sz in 16 24 32 48 64 128 256 512; do
			doicon -s "${sz}" \
				"assets/app-icon/hicolor/${sz}x${sz}/apps/ai.storyteller.pdfcraft.png"
		done
		if [[ -f assets/app-icon/hicolor/scalable/apps/ai.storyteller.pdfcraft.svg ]]; then
			doicon -s scalable \
				assets/app-icon/hicolor/scalable/apps/ai.storyteller.pdfcraft.svg
		fi
	fi
}
