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
#include "TestUtil.h"
#include "../../src/Subtitles/STS.h"
#include "../../src/Subtitles/LibassContext.h"
#include "../../src/Subtitles/TextFile.h"
#include <map>
#include <string>

// External SSA/ASS files for libass used to be read in text mode and recoded
// by libass through libiconv: UTF-8 first, then "CP<n>" from the default
// style's charset. libiconv is gone (#4257), so DecodeSubtitleBytes does the
// recoding with Win32 and also understands UTF-16/UTF-32 BOMs, which libass
// never did. ReadAssFile reads the file in binary mode, so a 0x1A byte (the
// low byte of U+041A in UTF-16LE) no longer ends the file.
//
// A file that is not Unicode is converted the way the internal renderer
// converts it: each event and Style line with the charset of the style it
// names, with \fe switching inside the text, and the user's charset replacing
// a style charset of 0 (ANSI) or 1 (DEFAULT).

namespace
{
    // "A", U+041A, U+1F600 (a surrogate pair in UTF-16)
    const std::string textUtf8 = "A\xD0\x9A\xF0\x9F\x98\x80";
    const std::string bomUtf8 = "\xEF\xBB\xBF";

    // style Encodings by raw name, as STS keeps an ANSI file's names
    using Styles = std::map<std::string, int>;

    std::string Decode(const std::string& bytes, int overrideCharSet, const Styles& styles = {}, bool* ok = nullptr)
    {
        std::string out = "untouched";
        bool r = DecodeSubtitleBytes(bytes.data(), bytes.size(), overrideCharSet, [&](const CStringW& name) {
            std::string raw;
            for (int i = 0; i < name.GetLength(); i++) {
                raw.push_back((char)name[i]);
            }
            auto it = styles.find(raw);
            return it != styles.end() ? it->second : DEFAULT_CHARSET;
        }, out);
        if (ok) {
            *ok = r;
        } else {
            EXPECT_TRUE(r);
        }
        return out;
    }

    bool Rejects(const std::string& bytes)
    {
        bool ok;
        Decode(bytes, RUSSIAN_CHARSET, {}, &ok);
        return !ok;
    }

    std::string Bytes(std::initializer_list<int> b)
    {
        std::string s;
        for (int c : b) {
            s.push_back((char)c);
        }
        return s;
    }

    // what the system code page makes of bytes, as UTF-8, so a test holds on
    // any machine
    std::string AcpToUtf8(const std::string& bytes)
    {
        std::wstring w(MultiByteToWideChar(CP_ACP, 0, bytes.data(), (int)bytes.size(), nullptr, 0), L'\0');
        MultiByteToWideChar(CP_ACP, 0, bytes.data(), (int)bytes.size(), &w[0], (int)w.size());
        std::string s(WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr), '\0');
        WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), &s[0], (int)s.size(), nullptr, nullptr);
        return s;
    }

    std::string Lines(std::initializer_list<std::string> lines)
    {
        std::string s;
        for (const auto& l : lines) {
            s += l + "\r\n";
        }
        return s;
    }

    const std::string styleFormat = "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding";
    const std::string eventFormat = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text";

    std::string Style(const std::string& name, int encoding)
    {
        return "Style: " + name + ",Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10," + std::to_string(encoding);
    }

    std::string Event(const std::string& style, const std::string& text, const std::string& kind = "Dialogue")
    {
        return kind + ": 0,0:00:01.00,0:00:02.00," + style + ",,0,0,0,," + text;
    }

    // "Кот" and "Имя" in Windows-1251, "café" in Windows-1252, "αβγ" in Windows-1253
    const std::string kot1251 = "\xCA\xEE\xF2", kotUtf8 = "\xD0\x9A\xD0\xBE\xD1\x82";
    const std::string kot1252Utf8 = "\xC3\x8A\xC3\xAE\xC3\xB2"; // the same bytes read as Windows-1252
    const std::string imya1251 = "\xC8\xEC\xFF", imyaUtf8 = "\xD0\x98\xD0\xBC\xD1\x8F";
    const std::string cafe1252 = "caf\xE9", cafeUtf8 = "caf\xC3\xA9";
    const std::string greek1253 = "\xE1\xE2\xE3", greekUtf8 = "\xCE\xB1\xCE\xB2\xCE\xB3";
}

TEST(LibassDecode, Utf8IsKept)
{
    EXPECT_EQ(Decode(textUtf8, DEFAULT_CHARSET), textUtf8);
    EXPECT_EQ(Decode(textUtf8, RUSSIAN_CHARSET), textUtf8) << "valid UTF-8 wins over the style's charset";
    EXPECT_EQ(Decode(bomUtf8 + textUtf8, RUSSIAN_CHARSET), bomUtf8 + textUtf8) << "the BOM stays, libass skips it";
    EXPECT_EQ(Decode("", RUSSIAN_CHARSET), "");
}

TEST(LibassDecode, Utf16WithBom)
{
    std::string le = Bytes({ 0xFF, 0xFE, 'A', 0, 0x1A, 0x04, 0x3D, 0xD8, 0x00, 0xDE });
    std::string be = Bytes({ 0xFE, 0xFF, 0, 'A', 0x04, 0x1A, 0xD8, 0x3D, 0xDE, 0x00 });
    EXPECT_EQ(Decode(le, DEFAULT_CHARSET), bomUtf8 + textUtf8);
    EXPECT_EQ(Decode(be, RUSSIAN_CHARSET), bomUtf8 + textUtf8);
}

TEST(LibassDecode, Utf32WithBom)
{
    std::string le = Bytes({ 0xFF, 0xFE, 0, 0, 'A', 0, 0, 0, 0x1A, 0x04, 0, 0, 0x00, 0xF6, 0x01, 0 });
    std::string be = Bytes({ 0, 0, 0xFE, 0xFF, 0, 0, 0, 'A', 0, 0, 0x04, 0x1A, 0, 0x01, 0xF6, 0x00 });
    EXPECT_EQ(Decode(le, DEFAULT_CHARSET), bomUtf8 + textUtf8);
    EXPECT_EQ(Decode(be, RUSSIAN_CHARSET), bomUtf8 + textUtf8);
}

TEST(LibassDecode, InvalidUnicodeFailsTheLoad)
{
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 'A', 0, 'B' }))) << "odd-length UTF-16LE";
    EXPECT_TRUE(Rejects(Bytes({ 0xFE, 0xFF, 0, 'A', 0 }))) << "odd-length UTF-16BE";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0x00, 0xD8, 'A', 0 }))) << "high surrogate without its pair";
    EXPECT_TRUE(Rejects(Bytes({ 0xFE, 0xFF, 0, 'A', 0xDC, 0x00 }))) << "lone low surrogate";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0, 0, 'A', 0, 0 }))) << "UTF-32 size not a multiple of 4";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0, 0, 0x00, 0xD8, 0, 0 }))) << "UTF-32 surrogate";
    EXPECT_TRUE(Rejects(Bytes({ 0, 0, 0xFE, 0xFF, 0, 0x11, 0, 0 }))) << "UTF-32 above U+10FFFF";
}

TEST(LibassDecode, InvalidUtf8UsesTheUserCharset)
{
    // a line that names no style converts with the user's charset
    EXPECT_EQ(Decode(kot1251, RUSSIAN_CHARSET), kotUtf8);
    EXPECT_EQ(Decode(kot1251, DEFAULT_CHARSET), AcpToUtf8(kot1251)) << "DEFAULT_CHARSET converts from the system code page";
    EXPECT_EQ(Decode(kot1251, ANSI_CHARSET), AcpToUtf8(kot1251)) << "ANSI_CHARSET overrides nothing, so DEFAULT_CHARSET applies";
    EXPECT_NE(Decode(kot1251, DEFAULT_CHARSET), kot1251) << "invalid UTF-8 never reaches libass";
}

TEST(LibassDecode, AnsiEventsUseTheirStyleCharset)
{
    std::string file = Lines({ "[V4+ Styles]", styleFormat, Style("Cyr", RUSSIAN_CHARSET), Style("Lat", ANSI_CHARSET), "",
                               "[Events]", eventFormat, Event("Cyr", kot1251), Event("Lat", cafe1252), Event("*Cyr", kot1251, "Comment"), Event("cyr", kot1251) });
    // a leading '*' is dropped from the name as STS drops it; "cyr" is not
    // "Cyr", so it takes the Default style, here Windows-1252
    EXPECT_EQ(Decode(file, ANSI_CHARSET, { { "Cyr", RUSSIAN_CHARSET }, { "Lat", ANSI_CHARSET }, { "Default", ANSI_CHARSET } }),
              Lines({ "[V4+ Styles]", styleFormat, Style("Cyr", RUSSIAN_CHARSET), Style("Lat", ANSI_CHARSET), "",
                      "[Events]", eventFormat, Event("Cyr", kotUtf8), Event("Lat", cafeUtf8), Event("*Cyr", kotUtf8, "Comment"), Event("cyr", kot1252Utf8) }));
}

TEST(LibassDecode, AnsiStyleNamesUseTheirOwnCharset)
{
    // a Style line converts with its own Encoding and so does an event that
    // names it, so libass still matches the two
    std::string file = Lines({ "[V4+ Styles]", styleFormat, Style(imya1251, RUSSIAN_CHARSET), Style("Default", ANSI_CHARSET), "",
                               "[Events]", eventFormat, Event(imya1251, kot1251), Event("Default", cafe1252) });
    Styles styles = { { imya1251, RUSSIAN_CHARSET }, { "Default", ANSI_CHARSET } };
    EXPECT_EQ(Decode(file, ANSI_CHARSET, styles),
              Lines({ "[V4+ Styles]", styleFormat, Style(imyaUtf8, RUSSIAN_CHARSET), Style("Default", ANSI_CHARSET), "",
                      "[Events]", eventFormat, Event(imyaUtf8, kotUtf8), Event("Default", cafeUtf8) }));

    CStringW path = testutil::WriteTemp(L"libass-decode-style-names.ass", file.data(), file.size());
    ASS_Library* lib = ass_library_init();
    ASS_Track* track = ReadAssFile(lib, path, ANSI_CHARSET, [&](const CStringW& name) {
        std::string raw;
        for (int i = 0; i < name.GetLength(); i++) {
            raw.push_back((char)name[i]);
        }
        auto it = styles.find(raw);
        return it != styles.end() ? it->second : DEFAULT_CHARSET;
    });
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_STREQ(track->styles[track->events[0].Style].Name, imyaUtf8.c_str());
    EXPECT_STREQ(track->events[0].Text, kotUtf8.c_str());
    EXPECT_STREQ(track->events[1].Text, cafeUtf8.c_str());
    ass_free_track(track);
    ass_library_done(lib);
}

TEST(LibassDecode, UserCharsetOverridesAnsiAndDefaultStyles)
{
    std::string file = Lines({ Event("Ansi", kot1251), Event("Dflt", kot1251), Event("Greek", greek1253) });
    Styles styles = { { "Ansi", ANSI_CHARSET }, { "Dflt", DEFAULT_CHARSET }, { "Greek", GREEK_CHARSET } };
    EXPECT_EQ(Decode(file, RUSSIAN_CHARSET, styles),
              Lines({ Event("Ansi", kotUtf8), Event("Dflt", kotUtf8), Event("Greek", greekUtf8) }))
        << "0 and 1 take the user's charset, a specific one stays";
    EXPECT_EQ(Decode(file, ANSI_CHARSET, styles),
              Lines({ Event("Ansi", kot1252Utf8), Event("Dflt", AcpToUtf8(kot1251)), Event("Greek", greekUtf8) }))
        << "a user charset of 0 overrides nothing";
}

TEST(LibassDecode, FeSwitchesCharsetInsideTheText)
{
    Styles styles = { { "Lat", ANSI_CHARSET } };
    EXPECT_EQ(Decode(Lines({ Event("Lat", cafe1252 + " {\\fe204}" + kot1251 + "{\\fe}" + cafe1252) }), ANSI_CHARSET, styles),
              Lines({ Event("Lat", cafeUtf8 + " {\\fe204}" + kotUtf8 + "{\\fe}" + cafeUtf8) }));

    // the text is the last field of the [Events] Format, commas and all
    std::string shortFormat = "Format: Layer, Start, End, Style, Text";
    EXPECT_EQ(Decode(Lines({ "[Events]", shortFormat, "Dialogue: 0,0:00:01.00,0:00:02.00,Lat,a, {\\fe204}" + kot1251 }), ANSI_CHARSET, styles),
              Lines({ "[Events]", shortFormat, "Dialogue: 0,0:00:01.00,0:00:02.00,Lat,a, {\\fe204}" + kotUtf8 }));
}

namespace
{
    // line for line what CTextFile reads, which STS uses for the file, and
    // the lines of what libass is given, without its BOM
    void ExpectSameLinesAsCTextFile(const std::string& file, const std::string& out, const wchar_t* name)
    {
        CTextFile f(CTextFile::UTF8);
        ASSERT_TRUE(f.Open(testutil::WriteTemp(name, file)));
        std::vector<std::string> isr, libass;
        CStringW line;
        while (f.ReadString(line)) {
            isr.push_back(mpctest::ToUtf8(line, line.GetLength()));
        }
        EXPECT_EQ(f.GetEncoding(), CTextFile::UTF8);
        // no line after a final line end, as CTextFile reads it
        for (size_t pos = 3; pos < out.size();) {
            size_t eol = out.find("\r\n", pos);
            libass.push_back(out.substr(pos, eol == std::string::npos ? std::string::npos : eol - pos));
            if (eol == std::string::npos) {
                break;
            }
            pos = eol + 2;
        }
        EXPECT_EQ(libass, isr);
    }
}

TEST(LibassDecode, DamagedUtf8WithBomStaysUtf8AsTheInternalRendererReadsIt)
{
    // A UTF-8 BOM keeps CTextFile in UTF-8 whatever follows: each bad byte is
    // one '?' and the next byte is read as usual, and a sequence cut short by
    // the end of the file is dropped. Never the ANSI path, which would also
    // turn the BOM into three characters.
    std::string file = bomUtf8 + Lines({ Event("Default", cafe1252 + " au lait"), Event("Default", "a\x80" "b\xC0\xAF" "c" + kotUtf8),
                                         Event("Default", "\xE0\x80\x80" "d\xED\xA0\x80" "e") }) + "x\xE2\x82";
    Styles styles = { { "Default", RUSSIAN_CHARSET } };
    std::string out = Decode(file, RUSSIAN_CHARSET, styles);
    std::string head = bomUtf8 + Lines({ Event("Default", "caf? au lait"), Event("Default", "a?b??c" + kotUtf8) });
    EXPECT_EQ(out.substr(0, head.size()), head) << "the BOM stays, libass skips it";
    EXPECT_EQ(out.substr(out.size() - 3), "\r\nx");

    ExpectSameLinesAsCTextFile(file, out, L"libass-decode-bom-damaged.ass");
}

TEST(LibassDecode, DamagedUtf8WithBomKeepsTheLineEndAfterABadLeadByte)
{
    // 0xE9 announces two continuation bytes, and the line end is not them
    std::string file = bomUtf8 + Lines({ Event("Default", cafe1252), Event("Default", "next") });
    std::string out = Decode(file, RUSSIAN_CHARSET, { { "Default", RUSSIAN_CHARSET } });
    EXPECT_EQ(out, bomUtf8 + Lines({ Event("Default", "caf?"), Event("Default", "next") }));

    ExpectSameLinesAsCTextFile(file, out, L"libass-decode-bom-damaged-eol.ass");
}

namespace
{
    const char* assFile =
        "[Script Info]\r\n"
        "ScriptType: v4.00+\r\n\r\n"
        "[V4+ Styles]\r\n"
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\r\n"
        "Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\r\n\r\n"
        "[Events]\r\n"
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n"
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,%s\r\n"
        "Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Last\r\n";

    std::wstring AssFileText(const wchar_t* firstLine)
    {
        CStringW s;
        s.Format(CStringW(assFile), firstLine);
        return std::wstring(s);
    }

    // the Default style of assFile, Encoding 1
    int DefaultStyle(const CStringW&)
    {
        return DEFAULT_CHARSET;
    }
}

TEST(LibassDecode, ReadsAUtf16FilePastA1AByte)
{
    const wchar_t kot[] = { 0x041A, 0x043E, 0x0442, 0 };
    std::wstring text = std::wstring(1, (wchar_t)0xFEFF) + AssFileText(kot);
    CStringW path = testutil::WriteTemp(L"libass-decode-utf16le.ass", text.data(), text.size() * sizeof(wchar_t));
    ASSERT_EQ(testutil::ReadAll(path)[2], 0x5B) << "BOM, then '['";
    ASSERT_EQ(testutil::ReadAll(path)[text.find(kot) * 2], 0x1A);

    ASS_Library* lib = ass_library_init();
    ASS_Track* track = ReadAssFile(lib, path, DEFAULT_CHARSET, DefaultStyle);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_STREQ(track->events[0].Text, "\xD0\x9A\xD0\xBE\xD1\x82");
    EXPECT_STREQ(track->events[1].Text, "Last");
    ass_free_track(track);
    ass_library_done(lib);
}

TEST(LibassDecode, ReadsACodePageFile)
{
    CStringA bytes;
    bytes.Format(assFile, "\xCA\xEE\xF2");
    CStringW path = testutil::WriteTemp(L"libass-decode-cp1251.ass", (LPCSTR)bytes, bytes.GetLength());

    ASS_Library* lib = ass_library_init();
    ASS_Track* track = ReadAssFile(lib, path, RUSSIAN_CHARSET, DefaultStyle);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_STREQ(track->events[0].Text, "\xD0\x9A\xD0\xBE\xD1\x82");
    ass_free_track(track);
    ass_library_done(lib);

    // the UTF-16 version of the same file with an unpaired surrogate in it
    std::wstring utf16 = std::wstring(1, (wchar_t)0xFEFF) + AssFileText(L"bad");
    utf16[utf16.find(L"bad")] = 0xD800;
    CStringW bad = testutil::WriteTemp(L"libass-decode-bad.ass", utf16.data(), utf16.size() * sizeof(wchar_t));
    lib = ass_library_init();
    EXPECT_EQ(ReadAssFile(lib, bad, RUSSIAN_CHARSET, DefaultStyle), nullptr) << "invalid UTF-16 fails the load";
    ass_library_done(lib);
}

TEST(LibassDecode, DefaultCharsetReadsFromTheSystemCodePage)
{
    // DEFAULT_CHARSET is the user's charset unless they pick one, and
    // CharSetToCodePage turns it into 0 (CP_ACP). An even number of bytes, so
    // a DBCS system code page cannot pair the last one with '\r'.
    const std::string text = "\xCA\xEE\xF2\xE5";
    CStringA bytes;
    bytes.Format(assFile, text.c_str());
    CStringW path = testutil::WriteTemp(L"libass-decode-acp.ass", (LPCSTR)bytes, bytes.GetLength());

    ASS_Library* lib = ass_library_init();
    ASS_Track* track = ReadAssFile(lib, path, DEFAULT_CHARSET, DefaultStyle);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_EQ(std::string(track->events[0].Text), AcpToUtf8(text));
    EXPECT_STREQ(track->events[1].Text, "Last");
    ass_free_track(track);
    ass_library_done(lib);
}
