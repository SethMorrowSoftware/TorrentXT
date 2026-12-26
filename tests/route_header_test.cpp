/* route_header_test.cpp - a macOS build takes the SDK's <net/route.h>, not the
 * copy of Apple's header that libtorrent carries under the Apple Public Source
 * License (src/apple/libtorrent/aux_/route.h says why). Compiled with the
 * include folders libtorrent itself is compiled with, in their order, so this
 * include finds what src/enum_net.cpp finds. There is nothing to run: a wrong
 * header stops the build. The structure and the names below are the ones
 * enum_net.cpp reads the routing table with. */
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

#include "libtorrent/aux_/route.h"

#ifndef TORRENTXT_SYSTEM_ROUTE_H
#error "libtorrent/aux_/route.h is not src/apple's: this build takes libtorrent's copy of Apple's header"
#endif

int route_header_test()
{
    struct rt_msghdr message = {};
    message.rtm_version = RTM_VERSION;
    message.rtm_type = RTM_GET;
    message.rtm_flags = RTF_UP | RTF_GATEWAY;
    message.rtm_addrs = RTA_DST | RTA_GATEWAY | RTA_NETMASK;
    return message.rtm_addrs + RTAX_DST + RTAX_GATEWAY + RTAX_NETMASK + RTAX_MAX;
}
