#!/bin/sh
#
# Xcode Cloud runs this right after cloning, before it resolves packages or builds anything.
#
# The Xcode project isn't committed, since `project.yml` is the source of truth. So this script
# generates it, resolves its packages and sets up iOS signing and the build number. Nothing it
# produces is committed, so nothing can drift from the spec.

set -eu

cd "${CI_PRIMARY_REPOSITORY_PATH:?Run by Xcode Cloud, which sets CI_PRIMARY_REPOSITORY_PATH}"

# No `brew update` first: it takes minutes on a fresh runner and only matters if a newer XcodeGen
# than the preinstalled formula is needed.
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
brew install xcodegen

xcodegen generate

# Xcode Cloud builds with automatic package resolution turned off, so a `Package.resolved` has to
# exist already. A committed copy would drift from `project.yml`. Resolving here produces it from
# the spec on every build, the same way the GitHub release workflow does for the Mac.
#
# Xcode Cloud turns resolution off for the whole machine through Xcode's user defaults, not only
# for its own build. Without the overrides, this command also refuses to resolve and exits with 74
# ("a resolved file is required when automatic dependency resolution is disabled"). Arguments
# outrank stored defaults, and they apply to this command only.
xcodebuild -resolvePackageDependencies -project ReadRead.xcodeproj -scheme ReadRead \
	-IDEDisableAutomaticPackageResolution=NO \
	-IDEPackageOnlyUseVersionsFromResolvedFile=NO

# The committed `Signing.xcconfig` signs ad-hoc, which can't produce an iOS archive. Its
# `#include?` picks this file up, as it does a developer's own local copy. Xcode Cloud manages the
# certificates and profiles itself; it only needs Automatic style and the team. Same values as
# `Signing.local.xcconfig.example`, without the Mac lines: the Mac is built by GitHub Actions.
cat > Config/Signing.local.xcconfig <<'XCCONFIG'
// Written by ci_scripts/ci_post_clone.sh for Xcode Cloud.
CODE_SIGN_STYLE[sdk=iphoneos*] = Automatic
CODE_SIGN_IDENTITY[sdk=iphoneos*] = Apple Development
DEVELOPMENT_TEAM[sdk=iphoneos*] = QR2CW5GWB2
XCCONFIG

# App Store Connect wants a new build number for every upload, but `project.yml` uses the version,
# which stays the same between releases. So the build number is Xcode Cloud's own, which it counts
# up with every build. This file belongs to the target and outranks the project's setting. The Mac
# releases aren't affected: Sparkle compares their build numbers, and those stay the version.
cat >> Config/Signing.local.xcconfig <<XCCONFIG
CURRENT_PROJECT_VERSION = ${CI_BUILD_NUMBER:?Set by Xcode Cloud}
XCCONFIG
