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
#include "../../src/Subtitles/STS.h"
#include "../../src/Subtitles/LibassContext.h"
#include "../../src/Subtitles/LibassTimeline.h"
#include <atomic>
#include <string>
#include <thread>
#include <vector>

// The subpic queue's provider lock (SubPicProviderWithSharedLock in
// src/SubPic/SubPicQueueImpl.h) is shared: the first locker takes the
// subtitle lock and later ones only count themselves in. So the queue's
// thread and the presenter's blocking LookupSubPic can both be inside
// GetStartPosition at once. LibassContext rebuilds its timeline lazily
// there, after the track gained an event, and both threads used to run
// LibassTimeline::Build into the same vector: a CRT heap assert in Debug,
// heap corruption in Release (#4257, reported by clsid2 with the queue on
// and an embedded libass track).
//
// Here the track gains an event, as the input pin does under the exclusive
// lock, then several threads ask GetStartPosition together, as readers under
// the shared lock do. Repeated, because each round is one chance for the
// threads to meet inside Build. Isolated, because the unfixed build dies.

namespace
{
    const std::string header =
        "[Script Info]\r\nScriptType: v4.00+\r\nPlayResX: 1280\r\nPlayResY: 720\r\n\r\n"
        "[V4+ Styles]\r\n"
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\r\n"
        "Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\r\n\r\n"
        "[Events]\r\n"
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n";

    struct Track {
        CSimpleTextSubtitle sts;
        LibassContext ctx{ &sts };
        int readOrder = 0;
        Track() {
            sts.m_subtitleType = Subtitle::ASS;
            std::vector<char> block(header.begin(), header.end());
            ctx.LoadASSTrack(block.data(), (int)block.size(), Subtitle::ASS);
        }
        // one Matroska-style block, as the input pin hands it over; overlapping
        // events so the timeline has many segments to build
        bool Add(long long startMs, long long durationMs) {
            std::string line = std::to_string(readOrder++) + ",0,Default,,0,0,0,,line";
            return ctx.ProcessChunk(line.data(), (int)line.size(), startMs * 10000, (startMs + durationMs) * 10000);
        }
    };
}

TEST_ISOLATED(LibassConcurrency, ReadersRebuildTheTimelineTogether)
{
    Track t;
    ASSERT_TRUE(t.ctx.m_assloaded);
    for (int i = 0; i < 2000; i++) {
        ASSERT_TRUE(t.Add(i * 700LL, 1500 + (i % 7) * 300LL));
    }

    const int readers = 4;
    const int rounds = 200;
    for (int round = 0; round < rounds; round++) {
        // the writer's turn, alone: one more event, so the next reader rebuilds
        ASSERT_TRUE(t.Add(round * 1300LL, 2000));

        std::atomic<int> waiting{ readers };
        std::vector<POSITION> got(readers);
        std::vector<std::thread> threads;
        const REFERENCE_TIME rt = (round * 1300LL + 500) * 10000;
        for (int r = 0; r < readers; r++) {
            threads.emplace_back([&, r] {
                waiting--;
                while (waiting.load() > 0) {
                    std::this_thread::yield();
                }
                got[r] = t.ctx.GetStartPosition(rt, 25.0);
            });
        }
        for (auto& th : threads) {
            th.join();
        }
        for (int r = 1; r < readers; r++) {
            ASSERT_EQ(got[r], got[0]) << "round " << round << ", reader " << r;
        }
        ASSERT_NE(got[0], nullptr) << "round " << round;
    }

    // what the readers left behind is the timeline a single build makes
    LibassTimeline expected;
    expected.Build(t.ctx.m_track.get(), 1);
    size_t n = 0;
    for (POSITION pos = t.ctx.GetStartPosition(0, 25.0); pos; pos = t.ctx.GetNext(pos), n++) {
        ASSERT_LT(n, expected.Count());
        EXPECT_EQ(t.ctx.GetStart(pos), expected.At(n).start * 10000) << "segment " << n;
        EXPECT_EQ(t.ctx.GetStop(pos), expected.At(n).stop * 10000) << "segment " << n;
    }
    EXPECT_EQ(n, expected.Count());
}
