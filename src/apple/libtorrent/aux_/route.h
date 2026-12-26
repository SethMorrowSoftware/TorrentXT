/* route.h - the macOS SDK's own <net/route.h>, under the name libtorrent asks
 * for.
 *
 * libtorrent's src/enum_net.cpp takes "libtorrent/aux_/route.h", a copy of
 * Apple's header, wherever TARGET_OS_IPHONE is DEFINED, and the iPhone SDK is
 * the one that lacks the header. But TargetConditionals.h defines that name on
 * every Apple platform (as 0 on a Mac), so a Mac build took the copy too. The
 * copy is under the Apple Public Source License 2.0, which nothing else in
 * this library is, and a Mac has the header itself. CMakeLists.txt puts this
 * folder in front of libtorrent's own on macOS, so the name leads here;
 * tests/route_header_test.cpp fails the build if it ever leads elsewhere.
 */
#ifndef TORRENTXT_SYSTEM_ROUTE_H
#define TORRENTXT_SYSTEM_ROUTE_H

#include <net/route.h>

#endif
