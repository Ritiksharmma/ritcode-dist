#!/bin/sh
# RitCode installer for macOS and Linux.
#
# Proprietary. (c) 2026 Ritik Sharma. All rights reserved.
#
# Downloads the prebuilt `ritcode` binary from GitHub Releases, verifies its
# SHA256 and a detached publisher signature before trusting it, and installs it user-local with no sudo:
#
#     curl -fsSL https://raw.githubusercontent.com/ritiksharmma/ritcode-dist/main/install.sh | sh
#
# Environment:
#   RITCODE_HOME            install root (default: ~/.ritcode)
#   RITCODE_VERSION         install a specific tag (e.g. v0.1.0) instead of latest
#   RITCODE_NO_MODIFY_PATH  when "1", never edit a shell profile; only print PATH help

set -eu

REPO="ritiksharmma/ritcode-dist"
API="https://api.github.com/repos/${REPO}"
HOME_DIR="${RITCODE_HOME:-$HOME/.ritcode}"
BIN_DIR="$HOME_DIR/bin"

# Archive ceilings (M17): refuse absurd downloads / zip bombs before extract.
MAX_ARCHIVE_BYTES=104857600    # 100 MiB compressed
MAX_UNPACKED_BYTES=209715200   # 200 MiB gzip-reported uncompressed
MAX_ARCHIVE_ENTRIES=256
MAX_SINGLE_FILE_BYTES=104857600 # 100 MiB per extracted file

say() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}
need() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"; }

# ---- 1. detect OS and architecture, map to a target triple -------------------

detect_target() {
	os=$(uname -s)
	arch=$(uname -m)
	case "$os" in
	Darwin) os=macos ;;
	Linux) os=linux ;;
	*) die "unsupported OS: $os (RitCode ships macOS and Linux here; Windows uses install.ps1)" ;;
	esac
	case "$arch" in
	arm64 | aarch64) arch=aarch64 ;;
	x86_64 | amd64) arch=x86_64 ;;
	*) die "unsupported architecture: $arch" ;;
	esac
	case "$os-$arch" in
	macos-aarch64) echo "aarch64-apple-darwin" ;;
	macos-x86_64) echo "x86_64-apple-darwin" ;;
	linux-x86_64) echo "x86_64-unknown-linux-gnu" ;;
	linux-aarch64) echo "aarch64-unknown-linux-gnu" ;;
	*) die "no RitCode release for $os-$arch" ;;
	esac
}

# ---- 2. resolve the release and its asset URLs -------------------------------

resolve_release() {
	if [ -n "${RITCODE_VERSION:-}" ]; then
		tag="$RITCODE_VERSION"
		case "$tag" in v*) : ;; *) tag="v$tag" ;; esac
		url="$API/releases/tags/$tag"
	else
		url="$API/releases/latest"
	fi
	curl -fsSL -H "Accept: application/vnd.github+json" "$url" ||
		die "could not reach the GitHub Releases API at $url"
}

# The recent releases, newest first. Not every release is built for every platform.
recent_releases() {
	curl -fsSL -H "Accept: application/vnd.github+json" "$API/releases?per_page=30" ||
		die "could not reach the GitHub Releases API at $API/releases"
}

# Pull every asset download URL out of the release JSON without needing jq.
asset_urls() {
	grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+"' |
		sed -E 's/.*"(https[^"]+)".*/\1/'
}

# ---- 3. download, verify, and extract ----------------------------------------

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1" | awk '{print $1}'
	else
		die "no sha256 tool found (need sha256sum or shasum)"
	fi
}

# The publisher's raw Ed25519 release key. The Rust updater embeds the same key
# (crates/ritcode-update/src/release-signing-public-key.hex).
PUBLIC_KEY_HEX="239ea1a7d88b5cfaf5c74bbc1c5b15b10d4f9ad985f77800269c288ebc01317f"

# A known-answer vector (RFC 8032, section 7.1, test 2): the message is the one
# byte "r". A verifier is trusted with the release only after it accepts this
# signature and rejects it over a different message. That tells "this tool
# cannot do Ed25519" (the LibreSSL that macOS ships as /usr/bin/openssl) apart
# from "the release signature is bad".
KAT_KEY_HEX="3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"
KAT_SIG_HEX="92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"

# The DER prefix that turns a raw Ed25519 key into a SubjectPublicKeyInfo.
ED25519_SPKI_PREFIX_HEX="302a300506032b6570032100"

# Write the bytes a hex string names, using only POSIX printf.
hex_to_file() {
	hex=$1
	out=$2
	: >"$out"
	while [ -n "$hex" ]; do
		rest=${hex#??}
		byte=${hex%"$rest"}
		hex=$rest
		# shellcheck disable=SC2059
		printf "\\$(printf '%03o' "0x$byte")" >>"$out"
	done
}

openssl_verify() {
	openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$1" -in "$2" -sigfile "$3" >/dev/null 2>&1
}

perl_verify() {
	perl "$VERIFY_DIR/ed25519-verify.pl" "$1" "$2" "$3" >/dev/null 2>&1
}

# A pure-Perl Ed25519 verifier for machines whose openssl cannot do it. It uses
# only core modules, so the perl every macOS ships is enough.
write_perl_verifier() {
	cat >"$1" <<'PERL'
use strict;
use warnings;
use Math::BigInt;
use Digest::SHA;

# Usage: perl ed25519-verify.pl <public-key-hex> <message-file> <signature-file>
# Exit 0: the signature is valid. Exit 1: it is not. Exit 2: bad usage or I/O.
my ( $pub_hex, $msg_path, $sig_path ) = @ARGV;
exit 2 unless defined $sig_path && $pub_hex =~ /\A[0-9a-fA-F]{64}\z/;

my $p = Math::BigInt->new('0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffed');
my $d = Math::BigInt->new('0x52036cee2b6ffe738cc740797779e89800700a4d4141d8ab75eb4dca135978a3');
my $l = Math::BigInt->new('0x1000000000000000000000000000000014def9dea2f79cd65812631a5cf5d3ed');
my $sqrt_m1 = Math::BigInt->new('0x2b8324804fc1df0b2b4d00993dfbd7a72f431806ad2fe478c4ee1b274a0ea0b0');
my $bx = Math::BigInt->new('0x216936d3cd6e53fec0a4e231fdd6dc5c692cc7609525a7b2c9562d608f25d51a');
my $by = Math::BigInt->new('0x6666666666666666666666666666666666666666666666666666666666666658');

sub from_le { return Math::BigInt->new( '0x' . unpack( 'H*', scalar reverse $_[0] ) ); }

sub to_le32 {
    my $hex = substr( $_[0]->as_hex, 2 );
    $hex = ( '0' x ( 64 - length $hex ) ) . $hex;
    return scalar reverse pack( 'H*', $hex );
}

# Extended twisted-Edwards coordinates (X, Y, Z, T). The unified addition law
# is complete on this curve, so it also doubles.
sub point_add {
    my ( $x1, $y1, $z1, $t1 ) = @{ $_[0] };
    my ( $x2, $y2, $z2, $t2 ) = @{ $_[1] };
    my $a = ( ( $y1 - $x1 ) * ( $y2 - $x2 ) ) % $p;
    my $b = ( ( $y1 + $x1 ) * ( $y2 + $x2 ) ) % $p;
    my $c = ( $t1 * $d * $t2 * 2 ) % $p;
    my $dd = ( $z1 * $z2 * 2 ) % $p;
    my ( $e, $f, $g, $h ) = ( $b - $a, $dd - $c, $dd + $c, $b + $a );
    return [ ( $e * $f ) % $p, ( $g * $h ) % $p, ( $f * $g ) % $p, ( $e * $h ) % $p ];
}

sub read_file {
    open( my $fh, '<:raw', $_[0] ) or exit 2;
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return $bytes;
}

my $pub = pack( 'H*', $pub_hex );
my $sig = read_file($sig_path);
exit 1 unless length($sig) == 64;
my $r_bytes = substr( $sig, 0, 32 );
my $s = from_le( substr( $sig, 32, 32 ) );
exit 1 unless $s < $l;

# Decompress the public key A, then negate it.
my $y = from_le($pub);
my $sign = $y->copy->brsft(255);
$y = $y % ( Math::BigInt->new(2)->bpow(255) );
exit 1 unless $y < $p;
my $u = ( $y * $y - 1 ) % $p;
my $v = ( $d * $y * $y + 1 ) % $p;
my $x2 = ( $u * $v->copy->bmodinv($p) ) % $p;
my $x = $x2->copy->bmodpow( ( $p + 3 ) / 8, $p );
$x = ( $x * $sqrt_m1 ) % $p unless ( ( $x * $x - $x2 ) % $p )->is_zero;
exit 1 unless ( ( $x * $x - $x2 ) % $p )->is_zero;
exit 1 if $x->is_zero && !$sign->is_zero;
$x = $p - $x unless ( $x % 2 ) == $sign;
my $neg_x = ( $p - $x ) % $p;
my $neg_a = [ $neg_x, $y, Math::BigInt->new(1), ( $neg_x * $y ) % $p ];

my $sha = Digest::SHA->new(512);
$sha->add( $r_bytes, $pub );
open( my $msg, '<:raw', $msg_path ) or exit 2;
$sha->addfile($msg);
close $msg;
my $k = from_le( $sha->digest ) % $l;

# R' = [s]B + [k](-A), with both scalars walked together (Shamir's trick).
my $base = [ $bx, $by, Math::BigInt->new(1), ( $bx * $by ) % $p ];
my @table = ( undef, $base, $neg_a, point_add( $base, $neg_a ) );
my $s_bits = substr( $s->as_bin, 2 );
my $k_bits = substr( $k->as_bin, 2 );
my $width = length($s_bits) > length($k_bits) ? length($s_bits) : length($k_bits);
$s_bits = ( '0' x ( $width - length $s_bits ) ) . $s_bits;
$k_bits = ( '0' x ( $width - length $k_bits ) ) . $k_bits;
my $acc = [ Math::BigInt->new(0), Math::BigInt->new(1), Math::BigInt->new(1), Math::BigInt->new(0) ];
for my $i ( 0 .. $width - 1 ) {
    $acc = point_add( $acc, $acc );
    my $pick = substr( $s_bits, $i, 1 ) + 2 * substr( $k_bits, $i, 1 );
    $acc = point_add( $acc, $table[$pick] ) if $pick;
}

my $z_inv = $acc->[2]->copy->bmodinv($p);
my $rx = ( $acc->[0] * $z_inv ) % $p;
my $ry = ( $acc->[1] * $z_inv ) % $p;
my $encoded = $ry + ( $rx % 2 ) * Math::BigInt->new(2)->bpow(255);
exit( to_le32($encoded) eq $r_bytes ? 0 : 1 );
PERL
}

# Pick a verifier this machine can really run: `openssl` when it passes the
# known-answer check (OpenSSL 3 and newer), otherwise the bundled Perl one.
# Prints the choice. RITCODE_VERIFIER=openssl|perl pins it (used by the tests).
pick_verifier() {
	want=${RITCODE_VERIFIER:-auto}
	hex_to_file "$KAT_SIG_HEX" "$VERIFY_DIR/kat.sig"
	printf 'r' >"$VERIFY_DIR/kat.msg"
	printf 's' >"$VERIFY_DIR/kat.bad"
	if [ "$want" != "perl" ] && command -v openssl >/dev/null 2>&1; then
		hex_to_file "$ED25519_SPKI_PREFIX_HEX$KAT_KEY_HEX" "$VERIFY_DIR/kat.der"
		if openssl_verify "$VERIFY_DIR/kat.der" "$VERIFY_DIR/kat.msg" "$VERIFY_DIR/kat.sig" &&
			! openssl_verify "$VERIFY_DIR/kat.der" "$VERIFY_DIR/kat.bad" "$VERIFY_DIR/kat.sig"; then
			echo openssl
			return 0
		fi
	fi
	if [ "$want" != "openssl" ] && command -v perl >/dev/null 2>&1; then
		write_perl_verifier "$VERIFY_DIR/ed25519-verify.pl"
		if perl_verify "$KAT_KEY_HEX" "$VERIFY_DIR/kat.msg" "$VERIFY_DIR/kat.sig" &&
			! perl_verify "$KAT_KEY_HEX" "$VERIFY_DIR/kat.bad" "$VERIFY_DIR/kat.sig"; then
			echo perl
			return 0
		fi
	fi
	return 1
}

# Verify `signature` over `archive` with the hex key `key_hex`, using scratch
# space under `work`. Dies unless a working verifier accepts the signature.
verify_signature() {
	archive=$1
	signature=$2
	key_hex=$3
	VERIFY_DIR=$4/verify
	mkdir -p "$VERIFY_DIR"
	verifier=$(pick_verifier) ||
		die "cannot check the publisher signature on this machine: it needs OpenSSL 3 or newer, or Perl with Math::BigInt and Digest::SHA (refusing to install an unverified download)"
	case "$verifier" in
	openssl)
		hex_to_file "$ED25519_SPKI_PREFIX_HEX$key_hex" "$VERIFY_DIR/release.der"
		openssl_verify "$VERIFY_DIR/release.der" "$archive" "$signature" ||
			die "publisher signature verification failed (refusing to install)"
		;;
	perl)
		perl_verify "$key_hex" "$archive" "$signature" ||
			die "publisher signature verification failed (refusing to install)"
		;;
	esac
}

# Reject absolute paths, `..` components, and archives that expand too large.
# Loops in the main shell (not a pipe subshell) so `die` truly aborts.
assert_safe_archive() {
	archive=$1
	size=$(wc -c <"$archive" | tr -d ' \n')
	case "$size" in
	'' | *[!0-9]*) die "could not determine archive size" ;;
	esac
	if [ "$size" -gt "$MAX_ARCHIVE_BYTES" ]; then
		die "archive exceeds download ceiling ($size > $MAX_ARCHIVE_BYTES bytes)"
	fi

	# gzip -l reports the uncompressed tar stream size (good zip-bomb signal).
	if command -v gzip >/dev/null 2>&1; then
		uc=$(gzip -l "$archive" 2>/dev/null | awk 'NR==2 {print $2}')
		case "$uc" in
		'' | *[!0-9]*) : ;; # older/odd gzip; fall through to entry checks
		*)
			if [ "$uc" -gt "$MAX_UNPACKED_BYTES" ]; then
				die "archive uncompressed size exceeds ceiling ($uc > $MAX_UNPACKED_BYTES bytes)"
			fi
			;;
		esac
	fi

	entries=$(tar -tzf "$archive") || die "could not read archive contents"
	count=0
	oldifs=$IFS
	IFS='
'
	for entry in $entries; do
		count=$((count + 1))
		if [ "$count" -gt "$MAX_ARCHIVE_ENTRIES" ]; then
			die "archive has too many entries (max $MAX_ARCHIVE_ENTRIES)"
		fi
		case "$entry" in
		/* | ../* | */../* | */.. | ..) die "unsafe archive entry rejected: $entry" ;;
		esac
	done
	IFS=$oldifs
}

# After extract: refuse any single file over the per-file ceiling.
assert_extracted_ceilings() {
	dir=$1
	# Portable find; loop in this shell so die aborts the installer.
	# shellcheck disable=SC2044
	for f in $(find "$dir" -type f 2>/dev/null); do
		sz=$(wc -c <"$f" | tr -d ' \n')
		case "$sz" in
		'' | *[!0-9]*) continue ;;
		esac
		if [ "$sz" -gt "$MAX_SINGLE_FILE_BYTES" ]; then
			die "extracted file exceeds size ceiling: $f ($sz bytes)"
		fi
	done
}

main() {
	need curl
	need tar
	need uname

	target=$(detect_target)
	say "RitCode: resolving the latest release for $target"

	json=$(resolve_release)
	urls=$(printf '%s' "$json" | asset_urls)

	archive_url=$(printf '%s\n' "$urls" | grep -E "${target}\.tar\.gz$" | head -n1 || true)
	if [ -z "$archive_url" ] && [ -z "${RITCODE_VERSION:-}" ]; then
		say "RitCode: the newest release has no build for $target; taking the last one that has"
		json=$(recent_releases)
		urls=$(printf '%s' "$json" | asset_urls)
		archive_url=$(printf '%s\n' "$urls" | grep -E "${target}\.tar\.gz$" | head -n1 || true)
	fi
	# Checksum and signature of that very archive, never of another release.
	sha_url=$(printf '%s\n' "$urls" | grep -Fx "$archive_url.sha256" | head -n1 || true)
	sig_url=$(printf '%s\n' "$urls" | grep -Fx "$archive_url.sig" | head -n1 || true)
	[ -n "$archive_url" ] || die "no archive asset found for $target in the release"
	[ -n "$sha_url" ] || die "no checksum asset found for $target in the release"
	[ -n "$sig_url" ] || die "no publisher signature found for $target in the release"

	tmp=$(mktemp -d "${TMPDIR:-/tmp}/ritcode.XXXXXX") || die "could not create a temp dir"
	trap 'rm -rf "$tmp"' EXIT INT TERM

	archive="$tmp/$(basename "$archive_url")"
	sha_file="$tmp/$(basename "$sha_url")"
	sig_file="$tmp/$(basename "$sig_url")"

	say "RitCode: downloading $(basename "$archive_url")"
	# --max-filesize aborts early on oversized responses (curl 7.10+).
	curl -fsSL --max-filesize "$MAX_ARCHIVE_BYTES" "$archive_url" -o "$archive" ||
		die "download failed: $archive_url"
	curl -fsSL --max-filesize 1048576 "$sha_url" -o "$sha_file" ||
		die "checksum download failed: $sha_url"
	curl -fsSL --max-filesize 1048576 "$sig_url" -o "$sig_file" ||
		die "signature download failed: $sig_url"

	expected=$(awk '{print $1}' "$sha_file")
	actual=$(sha256_of "$archive")
	[ -n "$expected" ] || die "empty checksum file"
	if [ "$expected" != "$actual" ]; then
		die "checksum mismatch: expected $expected, got $actual (refusing to install)"
	fi
	say "RitCode: checksum verified"
	verify_signature "$archive" "$sig_file" "$PUBLIC_KEY_HEX" "$tmp"
	say "RitCode: publisher signature verified"

	assert_safe_archive "$archive"
	mkdir -p "$tmp/extract"
	tar -xzf "$archive" -C "$tmp/extract" || die "extraction failed"
	assert_extracted_ceilings "$tmp/extract"

	bin_src=$(find "$tmp/extract" -type f -name ritcode | head -n1 || true)
	[ -n "$bin_src" ] || die "no ritcode binary inside the archive"

	# ---- 4. install user-local, no sudo ----------------------------------

	mkdir -p "$BIN_DIR"
	mv "$bin_src" "$BIN_DIR/ritcode"
	chmod +x "$BIN_DIR/ritcode"
	# Sentinel so `ritcode uninstall` only deletes a real install home (H18).
	printf 'ritcode-install\n' >"$HOME_DIR/.ritcode-install"
	say "RitCode: installed to $BIN_DIR/ritcode"

	# macOS: clear the quarantine flag so Gatekeeper does not block first run.
	# Proper codesigning and notarization is the real fix and is not done yet.
	if [ "$(uname -s)" = "Darwin" ]; then
		xattr -d com.apple.quarantine "$BIN_DIR/ritcode" >/dev/null 2>&1 || true
	fi

	setup_path
	warn_if_shadowed
	say ""
	say "Done. Start RitCode with:"
	say "  ritcode"
}

# ---- 5. PATH handling --------------------------------------------------------

setup_path() {
	case ":$PATH:" in
	*":$BIN_DIR:"*)
		return 0
		;;
	esac

	if [ "${RITCODE_NO_MODIFY_PATH:-0}" != "1" ]; then
		profile=$(detect_profile)
		if [ -n "$profile" ]; then
			line="export PATH=\"$BIN_DIR:\$PATH\""
			if ! grep -qsF "$BIN_DIR" "$profile" 2>/dev/null; then
				{
					printf '\n# added by the RitCode installer\n'
					printf '%s\n' "$line"
				} >>"$profile"
			fi
			say "RitCode: added $BIN_DIR to your PATH in $profile"
			say "  open a new shell, or run: export PATH=\"$BIN_DIR:\$PATH\""
			return 0
		fi
	fi

	say ""
	say "Add $BIN_DIR to your PATH:"
	say "  zsh         echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/.zshrc"
	say "  bash        echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/.bashrc"
	say "  fish        fish_add_path $BIN_DIR"
	say "  PowerShell  \$env:PATH = \"$BIN_DIR:\$env:PATH\"   (add to your \$PROFILE)"
}

# ---- 6. shadow warning -------------------------------------------------------

# If some other `ritcode` earlier on PATH will run instead of the one we just
# installed, say so loudly. Non-destructive: we never touch the other file.
warn_if_shadowed() {
	active=$(command -v ritcode 2>/dev/null || true)
	[ -n "$active" ] || return 0
	[ "$active" = "$BIN_DIR/ritcode" ] && return 0
	warn "another 'ritcode' is already on your PATH and will run instead of the one just installed:"
	warn "    $active"
	warn "the binary just installed is at:"
	warn "    $BIN_DIR/ritcode"
	warn "remove the other one, or make sure $BIN_DIR comes first in PATH."
	warn "a new shell picks up the updated PATH."
}

# The profile file for the current login shell, if we can pick one safely.
detect_profile() {
	shell_name=$(basename "${SHELL:-}")
	case "$shell_name" in
	zsh) echo "$HOME/.zshrc" ;;
	bash)
		if [ -f "$HOME/.bashrc" ]; then echo "$HOME/.bashrc"; else echo "$HOME/.bash_profile"; fi
		;;
	*) echo "" ;;
	esac
}

if [ "${RITCODE_SELFTEST_SHADOW:-0}" = "1" ]; then
	warn_if_shadowed
	exit 0
fi

# Test hook: run only the signature check on local files, then exit. It never
# downloads or installs, so letting a test supply its own key is harmless.
if [ "${RITCODE_SELFTEST_VERIFY:-0}" = "1" ]; then
	selftest_tmp=$(mktemp -d "${TMPDIR:-/tmp}/ritcode.XXXXXX") || die "could not create a temp dir"
	trap 'rm -rf "$selftest_tmp"' EXIT INT TERM
	verify_signature "$RITCODE_SELFTEST_ARCHIVE" "$RITCODE_SELFTEST_SIGNATURE" \
		"${RITCODE_SELFTEST_KEY_HEX:-$PUBLIC_KEY_HEX}" "$selftest_tmp"
	say "RitCode: publisher signature verified"
	exit 0
fi

main "$@"
