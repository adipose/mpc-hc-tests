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
#include "../../src/mpc-hc/CommandLine.h"

// The frame-free parts of CCommandLine (src/mpc-hc/CommandLineParse.cpp,
// compiled into this project, ledger S8). UnpackCommandLine reads the
// WM_COPYDATA command line another instance sends, so every read must stay
// inside cbData, and IsOnYDLWhitelist decides which URLs go to yt-dlp.

namespace
{
    // The layout CMPlayerCApp::SendCommandLine builds: a DWORD count, then
    // each string with its terminator.
    std::vector<BYTE> Pack(const std::vector<CString>& args)
    {
        std::vector<BYTE> buff(sizeof(DWORD));
        *(DWORD*)buff.data() = (DWORD)args.size();
        for (const CString& s : args) {
            const BYTE* p = (const BYTE*)(LPCTSTR)s;
            buff.insert(buff.end(), p, p + (s.GetLength() + 1) * sizeof(TCHAR));
        }
        return buff;
    }

    // Unpacks the first cbData bytes of buff. Anything beyond cbData in buff
    // is there to show up in the result if the parser reads past the end.
    std::vector<CString> Unpack(std::vector<BYTE>& buff, DWORD cbData)
    {
        COPYDATASTRUCT cds = {};
        cds.dwData = 0x6ABE51;
        cds.cbData = cbData;
        cds.lpData = buff.data();
        std::list<CString> cmdln;
        CCommandLine::UnpackCommandLine(&cds, cmdln);
        return std::vector<CString>(cmdln.begin(), cmdln.end());
    }

    void AppendText(std::vector<BYTE>& buff, LPCTSTR text)
    {
        const BYTE* p = (const BYTE*)text;
        buff.insert(buff.end(), p, p + (_tcslen(text) + 1) * sizeof(TCHAR));
    }
}

TEST(CommandLineParse, PackedListRoundTrips)
{
    std::vector<CString> args = { _T("/new"), _T("C:\\media\\a file.mkv"), _T("/play"), _T("http://example.com/x?y=1") };
    std::vector<BYTE> buff = Pack(args);
    std::vector<CString> out = Unpack(buff, (DWORD)buff.size());
    EXPECT_EQ(out, args);
}

TEST(CommandLineParse, CountLargerThanStringsStopsAtCbData)
{
    std::vector<BYTE> buff = Pack({ _T("one"), _T("two") });
    *(DWORD*)buff.data() = 1000;
    DWORD cbData = (DWORD)buff.size();
    AppendText(buff, _T("beyond"));
    std::vector<CString> out = Unpack(buff, cbData);
    ASSERT_EQ(out.size(), 2u);
    EXPECT_EQ(out[0], CString(_T("one")));
    EXPECT_EQ(out[1], CString(_T("two")));
}

TEST(CommandLineParse, LastStringWithoutTerminatorIsCutAtCbData)
{
    std::vector<BYTE> buff = Pack({ _T("first"), _T("second") });
    // drop the final terminator from cbData, and put more text where it was
    DWORD cbData = (DWORD)(buff.size() - sizeof(TCHAR));
    buff.resize(cbData);
    AppendText(buff, _T("XYZ"));
    std::vector<CString> out = Unpack(buff, cbData);
    ASSERT_EQ(out.size(), 2u);
    EXPECT_EQ(out[0], CString(_T("first")));
    EXPECT_EQ(out[1], CString(_T("second")));
}

TEST(CommandLineParse, CbDataHoldsOnlyTheCount)
{
    std::vector<BYTE> buff = Pack({ _T("ignored") });
    std::vector<CString> out = Unpack(buff, sizeof(DWORD));
    EXPECT_TRUE(out.empty());
}

TEST(CommandLineParse, EmptyStringInTheMiddle)
{
    std::vector<CString> args = { _T("a"), _T(""), _T("b") };
    std::vector<BYTE> buff = Pack(args);
    std::vector<CString> out = Unpack(buff, (DWORD)buff.size());
    EXPECT_EQ(out, args);
}

TEST(CommandLineParse, WhitelistedHostMatches)
{
    EXPECT_TRUE(CCommandLine::IsOnYDLWhitelist(_T("https://www.youtube.com/watch?v=abc")));
    EXPECT_TRUE(CCommandLine::IsOnYDLWhitelist(_T("https://youtu.be/abc")));
    EXPECT_TRUE(CCommandLine::IsOnYDLWhitelist(_T("https://vimeo.com/123")));
}

TEST(CommandLineParse, UnrelatedUrlDoesNotMatch)
{
    EXPECT_FALSE(CCommandLine::IsOnYDLWhitelist(_T("https://example.com/video.mp4")));
    EXPECT_FALSE(CCommandLine::IsOnYDLWhitelist(_T("C:\\media\\youtube.mkv")));
    EXPECT_FALSE(CCommandLine::IsOnYDLWhitelist(_T("")));
}

TEST(CommandLineParse, WhitelistMatchesAnywhereInTheString)
{
    // a substring match, not a host match: current behaviour, asserted as is
    EXPECT_TRUE(CCommandLine::IsOnYDLWhitelist(_T("https://example.com/?next=youtube.com/watch")));
    EXPECT_TRUE(CCommandLine::IsOnYDLWhitelist(_T("https://notyoutube.com/x")));
    // and it is case sensitive
    EXPECT_FALSE(CCommandLine::IsOnYDLWhitelist(_T("https://www.YouTube.com/watch?v=abc")));
}
