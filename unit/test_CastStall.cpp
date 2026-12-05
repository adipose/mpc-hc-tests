/*
 * (C) 2026 see Authors.txt
 *
 * This file is part of MPC-HC.
 *
 * MPC-HC is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.
 *
 * MPC-HC is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 */

#include "stdafx.h"

// Casting is only on branches that carry PR #4128, so this file compiles to
// nothing anywhere else rather than breaking the unit build.
#if __has_include("../../src/mpc-hc/casting/CastTarget.h")
#include "../../src/mpc-hc/casting/CastTarget.h"

// CastDeviceStalled decides when a DLNA renderer that still answers PLAYING
// has in fact gone, the way a television switched off into network standby
// does (#4133). Ending a session that is really playing is the worse mistake,
// so most of these check that it holds back.

namespace
{
    constexpr ULONGLONG NEVER = ULLONG_MAX;

    bool Stalled(ULONGLONG frozenMs, ULONGLONG sinceFetchMs, bool fullyFetched = false,
                 bool reportsPlaying = true, bool pausedByUs = false, bool hasPlayed = true,
                 bool clockSeenMoving = true)
    {
        return CastDeviceStalled(reportsPlaying, pausedByUs, hasPlayed, clockSeenMoving,
                                 frozenMs, sinceFetchMs, fullyFetched);
    }
}

TEST(CastStall, FrozenClockAndNoFetchesIsLost)
{
    EXPECT_TRUE(Stalled(CAST_STALL_LOST_MS, CAST_STALL_LOST_MS));
    EXPECT_TRUE(Stalled(CAST_STALL_LOST_MS + 5000, NEVER));
}

TEST(CastStall, ShortFreezeIsNotLost)
{
    EXPECT_FALSE(Stalled(CAST_STALL_LOST_MS - 1, NEVER));
}

TEST(CastStall, DeviceStillFetchingIsNotLost)
{
    // a renderer rebuffering behind a frozen clock is still pulling the file
    EXPECT_FALSE(Stalled(CAST_STALL_LOST_MS * 4, 1000));
    EXPECT_FALSE(Stalled(CAST_STALL_LOST_MS * 4, CAST_STALL_LOST_MS - 1));
}

TEST(CastStall, FullyFetchedFileWaitsLongerAndIgnoresFetches)
{
    // a small file sits in the device's buffer, so its silence proves nothing
    EXPECT_FALSE(Stalled(CAST_STALL_LOST_MS, NEVER, true));
    EXPECT_FALSE(Stalled(CAST_STALL_FETCHED_LOST_MS - 1, NEVER, true));
    EXPECT_TRUE(Stalled(CAST_STALL_FETCHED_LOST_MS, 0, true));
}

TEST(CastStall, NotPlayingOrPausedByUsIsNeverLost)
{
    EXPECT_FALSE(Stalled(CAST_STALL_FETCHED_LOST_MS * 10, NEVER, false, false));
    EXPECT_FALSE(Stalled(CAST_STALL_FETCHED_LOST_MS * 10, NEVER, false, true, true));
}

TEST(CastStall, DeviceThatNeverPlayedOrNeverKeptTimeIsNotJudged)
{
    EXPECT_FALSE(Stalled(CAST_STALL_FETCHED_LOST_MS * 10, NEVER, false, true, false, false));
    EXPECT_FALSE(Stalled(CAST_STALL_FETCHED_LOST_MS * 10, NEVER, false, true, false, true, false));
}

#endif
