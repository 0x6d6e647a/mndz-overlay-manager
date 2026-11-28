# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

RUST_MIN_VER="1.95.0"

CRATES=""

declare -A GIT_CRATES=(
	[craft-audio]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/audio'
	[craft-cfb]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/cfb'
	[craft-codepage]='https://github.com/storytold/craft-libs;254e9a409b410dc93c0e06ff66cd1e767893ac32;craft-libs-%commit%/crates/codepage'
	[craft-codepage]='https://github.com/storytold/craft-libs;d0193d7e94b5ec180ecc2a152ea72047d39ac632;craft-libs-%commit%/crates/codepage'
	[craft-deckcraft-format]='https://github.com/storytold/craft-libs;254e9a409b410dc93c0e06ff66cd1e767893ac32;craft-libs-%commit%/crates/deckcraft-format'
	[craft-drawingml]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/drawingml'
	[craft-fonts-build]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/crates/fonts-build'
	[craft-i18n]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/crates/i18n'
	[craft-mcp-server]='https://github.com/storytold/craft-libs;bc186ca719958fcce3b6ee24794277eabed14609;craft-libs-%commit%/crates/mcp-server'
	[craft-media]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/media'
	[craft-metafile]='https://github.com/storytold/craft-libs;f428c3d36e0faf3924b76956a01334c051543527;craft-libs-%commit%/crates/metafile'
	[craft-mime]='https://github.com/storytold/craft-libs;254e9a409b410dc93c0e06ff66cd1e767893ac32;craft-libs-%commit%/crates/mime'
	[craft-opc]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/opc'
	[craft-pdf]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/crates/pdf'
	[craft-pptx]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/pptx'
	[craft-rtf]='https://github.com/storytold/craft-libs;d0193d7e94b5ec180ecc2a152ea72047d39ac632;craft-libs-%commit%/crates/rtf'
	[craft-ui]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/crates/ui'
	[craft-update]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/crates/update'
	[craft-video]='https://github.com/storytold/craft-libs;010702ee9b030844c852939095b1da0d0656a890;craft-libs-%commit%/crates/video'
	[craft-web-api]='https://github.com/storytold/craft-libs;fd5e2feff6ea25bed371a99cc732b3968d621505;craft-libs-%commit%/crates/web-api'
	[craft-web-host]='https://github.com/storytold/craft-libs;fd5e2feff6ea25bed371a99cc732b3968d621505;craft-libs-%commit%/crates/web-host'
	[craft-xml]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/xml'
	[craft-zip]='https://github.com/storytold/craft-libs;254e9a409b410dc93c0e06ff66cd1e767893ac32;craft-libs-%commit%/crates/zip'
	[craft-zip]='https://github.com/storytold/craft-libs;8048f8ef92da80fb3ce5a056d59ca591ee66faf1;craft-libs-%commit%/crates/zip'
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
	[krilla]='https://github.com/storytold/craft-libs;63196e66f3033a6623eb629af95a104d26986725;craft-libs-%commit%/vendor/krilla'
	[winit]='https://github.com/storytold/winit;a517b3846ee8457d84ee4975110bfda6797c44dc;winit-%commit%'
)

inherit cargo mndz-cargo desktop xdg

DESCRIPTION="Open-source native slide decks"
HOMEPAGE="https://getartcraft.com/apps/deckcraft https://github.com/storytold/deckcraft"
SRC_URI="https://github.com/storytold/deckcraft/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"
SRC_URI+=" https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/deckcraft-${PV}/deckcraft-${PV}-crates.tar.xz"
SRC_URI+=" ${CARGO_CRATE_URIS}"

LICENSE="|| ( MIT Apache-2.0 )"
# Dependent crate licenses
LICENSE+="
	Apache-2.0 BSD-2 BSD Boost-1.0 CDLA-Permissive-2.0 ISC MIT MPL-2.0
	UoI-NCSA Unicode-3.0 ZLIB
"
# crates/fonts/build.rs embeds OFL fonts from media-fonts/craft-fonts.
LICENSE+="OFL-1.1"
SLOT="0"
KEYWORDS="-* ~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~s390 ~sparc ~x86"
IUSE="+gui +cli +portal +X +wayland test"
REQUIRED_USE="|| ( gui cli ) gui? ( || ( X wayland ) )"
RESTRICT="!test? ( test )"

# gui still needs xdg-open.
DEPEND="
	gui? (
		media-libs/alsa-lib
	)
"
RDEPEND="
	gui? (
		media-libs/alsa-lib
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
BDEPEND="media-fonts/craft-fonts:="

src_prepare() {
	default
	mndz-cargo_rewrite_patch_git_pins
}

src_compile() {
	export CRAFT_FONTS_DIR=/usr/share/craft-fonts
	export CRAFT_FONTS_REQUIRED=1
	local -a pkgs=()
	use gui && pkgs+=( -p deckcraft )
	use cli && pkgs+=( -p deckcraft-cli )
	cargo_src_compile "${pkgs[@]}"
}

src_test() {
	# cargo_src_test would forward a package selection and drop the library crates.
	cargo_src_test --workspace --exclude deckcraft-web --exclude xtask
}

src_install() {
	# cargo install rejects -p. src_compile already built the selected bins.
	use gui && dobin "$(cargo_target_dir)/deckcraft"
	use cli && dobin "$(cargo_target_dir)/deckcraft-cli"

	use gui && QA_FLAGS_IGNORED+=" usr/bin/deckcraft"
	use cli && QA_FLAGS_IGNORED+=" usr/bin/deckcraft-cli"

	if use gui; then
		domenu packaging/linux/ai.storyteller.deckcraft.desktop
		insinto /usr/share/mime/packages
		newins packaging/linux/ai.storyteller.deckcraft.mime.xml \
			ai.storyteller.deckcraft.xml

		local rel_date
		if [[ -n ${SOURCE_DATE_EPOCH} ]]; then
			rel_date=$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%d) || die
		else
			rel_date=$(date -u +%Y-%m-%d) || die
		fi
		sed -e "s/@VERSION@/${PV}/g" -e "s/@DATE@/${rel_date}/g" \
			packaging/linux/ai.storyteller.deckcraft.metainfo.xml.in \
			> "${T}"/ai.storyteller.deckcraft.metainfo.xml || die
		insinto /usr/share/metainfo
		doins "${T}"/ai.storyteller.deckcraft.metainfo.xml

		local sz
		for sz in 16 24 32 48 64 128 256 512; do
			doicon -s "${sz}" \
				"assets/app-icon/hicolor/${sz}x${sz}/apps/ai.storyteller.deckcraft.png"
		done
		if [[ -f assets/app-icon/hicolor/scalable/apps/ai.storyteller.deckcraft.svg ]]; then
			doicon -s scalable \
				assets/app-icon/hicolor/scalable/apps/ai.storyteller.deckcraft.svg
		fi
	fi
}
