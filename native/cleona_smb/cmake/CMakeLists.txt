# libsmb2 (LGPL-2.1+, vendored under ../vendor/libsmb2, tag libsmb2-7.0.0)
# as ONE dynamic library for the media archive over SMB2/3 on Android and
# iOS (owner S436 E-9 "2c überall wo SMB fehlt implementieren", S437 E-6 "3 b":
# build libsmb2 ourselves; v4_2 §21.6 "Protocols: SMB/CIFS ... (mandatory)").
#
# Why this file is NOT native/cleona_smb/CMakeLists.txt: a CMakeLists.txt one
# directory under native/ declares a shim that ships on every platform
# (scripts/preflight.sh Check 5, Check 8 (b), Check 14b (b) derive the shim
# list from exactly that). libsmb2 is mobile-only on purpose: Linux uses the
# `smbclient` program, Windows the SMB client of Windows itself
# (lib/core/archive/smb_windows.dart). Shipping it on the desktop would be a
# second SMB client nobody calls. Android completeness is still asserted:
# Check 8 (a) derives libsmb2.so from scripts/build-android-libs.sh.
#
# DYNAMIC on every target, also iOS (CMAKE_SYSTEM_NAME=iOS builds a
# framework): LGPL-2.1 section 6 lets the user replace the library, which a
# static merge into the Runner binary would not allow.
#
# Crypto: none from outside. libsmb2 carries its own MD4/MD5/HMAC (NTLMv2),
# SHA-256/512, AES-CMAC/HMAC-SHA256 (signing) and AES-128-CCM (SMB3
# encryption, lib/aes128ccm.c over lib/aes_reference.c; on Apple through
# CommonCrypto, lib/aes_apple.c). AES-GCM would need OpenSSL 3 libcrypto
# (HAVE_OPENSSL, lib/smb3-seal.c) — not built: no OpenSSL in this tree.
# Kerberos (GSSAPI/krb5) is off: NTLMSSP only.
#
# Build: scripts/build-android-libs.sh smb2 (NDK toolchain file) and
# scripts/build-ios-libs.sh smb2 (macOS). Not part of the desktop builds.

cmake_minimum_required(VERSION 3.10)
project(cleona_smb2 C)

set(SMB2_SRC "${CMAKE_CURRENT_SOURCE_DIR}/../vendor/libsmb2")
set(SMB2_VERSION "7.0.0")

include(CheckIncludeFile)
include(CheckIncludeFiles)
include(CheckStructHasMember)
include(CheckSymbolExists)

# The probes of upstream cmake/ConfigureChecks.cmake that apply to Android
# and iOS (that file writes config.h relative to the top-level source dir
# and cannot be included from here).
check_include_file("arpa/inet.h" HAVE_ARPA_INET_H)
check_include_file("dlfcn.h" HAVE_DLFCN_H)
check_include_file("fcntl.h" HAVE_FCNTL_H)
check_include_file("CommonCrypto/CommonCryptor.h" HAVE_COMMONCRYPTO_COMMONCRYPTOR_H)
check_include_file("inttypes.h" HAVE_INTTYPES_H)
check_include_file("netdb.h" HAVE_NETDB_H)
check_include_file("netinet/in.h" HAVE_NETINET_IN_H)
check_include_files("sys/types.h;netinet/tcp.h" HAVE_NETINET_TCP_H)
check_include_file("poll.h" HAVE_POLL_H)
check_include_file("stdint.h" HAVE_STDINT_H)
check_include_file("stdio.h" HAVE_STDIO_H)
check_include_file("stdlib.h" HAVE_STDLIB_H)
check_include_file("strings.h" HAVE_STRINGS_H)
check_include_file("string.h" HAVE_STRING_H)
check_include_file("sys/ioctl.h" HAVE_SYS_IOCTL_H)
check_include_file("sys/poll.h" HAVE_SYS_POLL_H)
check_include_file("sys/socket.h" HAVE_SYS_SOCKET_H)
check_include_file("sys/stat.h" HAVE_SYS_STAT_H)
check_include_file("sys/types.h" HAVE_SYS_TYPES_H)
check_include_file("sys/uio.h" HAVE_SYS_UIO_H)
check_include_file("sys/_iovec.h" HAVE_SYS__IOVEC_H)
check_include_file("sys/time.h" HAVE_SYS_TIME_H)
check_include_file("sys/unistd.h" HAVE_SYS_UNISTD_H)
check_include_file("sys/errno.h" HAVE_SYS_ERRNO_H)
check_include_file("time.h" HAVE_TIME_H)
check_include_file("unistd.h" HAVE_UNISTD_H)
check_include_file("errno.h" HAVE_ERRNO_H)
check_include_file("stddef.h" STDC_HEADERS)
check_struct_has_member("struct sockaddr" sa_len sys/socket.h HAVE_SOCKADDR_LEN)
check_struct_has_member("struct sockaddr_storage" ss_family sys/socket.h HAVE_SOCKADDR_STORAGE)
check_struct_has_member("struct linger" l_linger sys/socket.h HAVE_LINGER)

set(PACKAGE "libsmb2")
set(PACKAGE_NAME "libsmb2")
set(PACKAGE_VERSION "${SMB2_VERSION}")
set(PACKAGE_STRING "libsmb2 ${SMB2_VERSION}")
set(PACKAGE_TARNAME "libsmb2")
set(PACKAGE_URL "https://github.com/sahlberg/libsmb2")
set(VERSION "${SMB2_VERSION}")
configure_file("${SMB2_SRC}/cmake/config.h.cmake" "${CMAKE_CURRENT_BINARY_DIR}/config.h")

# Random bytes for smb2_random_bytes() (client challenge, nonces): the
# strong sources, as upstream probes them.
check_symbol_exists(arc4random_buf "stdlib.h" HAVE_ARC4RANDOM_BUF)
check_symbol_exists(getrandom "sys/random.h" HAVE_GETRANDOM)

set(SMB2_SOURCES
    aes.c aes_reference.c aes128ccm.c aes_apple.c alloc.c asn1-ber.c compat.c
    errors.c hmac.c hmac-md5.c init.c libsmb2.c md4c.c md5.c ntlmssp.c pdu.c
    quic.c smbdirect.c sha1.c sha224-256.c sha384-512.c
    smb2-cmd-cancel.c smb2-cmd-close.c smb2-cmd-create.c smb2-cmd-echo.c
    smb2-cmd-error.c smb2-cmd-flush.c smb2-cmd-ioctl.c smb2-cmd-lock.c
    smb2-cmd-logoff.c smb2-cmd-negotiate.c smb2-cmd-notify-change.c
    smb2-cmd-oplock-break.c smb2-cmd-query-directory.c smb2-cmd-query-info.c
    smb2-cmd-read.c smb2-cmd-session-setup.c smb2-cmd-set-info.c
    smb2-cmd-tree-connect.c smb2-cmd-tree-disconnect.c smb2-cmd-write.c
    smb2-data-file-info.c smb2-data-filesystem-info.c
    smb2-data-security-descriptor.c smb2-data-reparse-point.c
    smb2-share-enum.c smb3-seal.c smb2-signing.c socket.c spnego-wrapper.c
    sync.c timestamps.c unicode.c usha.c)
list(TRANSFORM SMB2_SOURCES PREPEND "${SMB2_SRC}/lib/")

add_library(smb2 SHARED ${SMB2_SOURCES})
target_include_directories(smb2 PRIVATE
    "${CMAKE_CURRENT_BINARY_DIR}"
    "${SMB2_SRC}/include"
    "${SMB2_SRC}/include/smb2"
    "${SMB2_SRC}/lib")
target_compile_definitions(smb2 PRIVATE
    HAVE_CONFIG_H
    _FILE_OFFSET_BITS=64
    "_U_=__attribute__((unused))"
    $<$<BOOL:${HAVE_ARC4RANDOM_BUF}>:HAVE_ARC4RANDOM_BUF>
    $<$<BOOL:${HAVE_GETRANDOM}>:HAVE_SYS_RANDOM_H>
    $<$<BOOL:${HAVE_GETRANDOM}>:HAVE_GETRANDOM>
    HAVE_DEV_URANDOM)

# Exactly the public API of upstream (lib/libsmb2.syms) is visible — on
# Android through a version script, on Apple through an exported symbols
# list derived from the same file.
set(SMB2_SYMS "${SMB2_SRC}/lib/libsmb2.syms")
if(APPLE)
  file(STRINGS "${SMB2_SYMS}" _smb2_syms REGEX "^[A-Za-z_][A-Za-z0-9_]*$")
  list(TRANSFORM _smb2_syms PREPEND "_")
  string(REPLACE ";" "\n" _smb2_exp "${_smb2_syms}")
  file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/smb2.exp" "${_smb2_exp}\n")
  set_target_properties(smb2 PROPERTIES
      FRAMEWORK TRUE
      MACOSX_FRAMEWORK_IDENTIFIER chat.cleona.smb2
      MACOSX_FRAMEWORK_SHORT_VERSION_STRING "${SMB2_VERSION}"
      MACOSX_FRAMEWORK_BUNDLE_VERSION "${SMB2_VERSION}"
      LINK_FLAGS "-Wl,-exported_symbols_list,${CMAKE_CURRENT_BINARY_DIR}/smb2.exp")
  # CommonCrypto (lib/aes_apple.c) lives in libSystem; no extra framework.
else()
  file(STRINGS "${SMB2_SYMS}" _smb2_syms REGEX "^[A-Za-z_][A-Za-z0-9_]*$")
  string(REPLACE ";" ";\n    " _smb2_vs "${_smb2_syms}")
  file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/smb2.map"
       "{\n  global:\n    ${_smb2_vs};\n  local: *;\n};\n")
  target_link_options(smb2 PRIVATE
      "-Wl,--version-script=${CMAKE_CURRENT_BINARY_DIR}/smb2.map")
endif()
