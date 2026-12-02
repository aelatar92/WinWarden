// WinWarden: reader/writer for Group Policy Registry.pol files (PReg version 1).
// Format: "PReg" + uint32 version, then entries  [key;value;type;size;data]  where the brackets,
// semicolons, key and value name are UTF-16LE (names null-terminated) and type/size are uint32 LE.
// Compiled at runtime with Add-Type, so this must stay C# 5.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace WinWarden
{
    public class PolEntry
    {
        public string Key { get; set; }
        public string ValueName { get; set; }
        public int Type { get; set; }
        public byte[] Data { get; set; }
    }

    public static class PolFile
    {
        private const uint Signature = 0x67655250; // "PReg"

        public static List<PolEntry> Read(string path)
        {
            List<PolEntry> list = new List<PolEntry>();
            if (!File.Exists(path)) return list;
            byte[] b = File.ReadAllBytes(path);
            if (b.Length < 8) return list;
            if (BitConverter.ToUInt32(b, 0) != Signature) throw new InvalidDataException("Not a Registry.pol file: " + path);
            int p = 8;
            while (p + 2 <= b.Length)
            {
                Expect(b, ref p, '[');
                string key = ReadString(b, ref p);
                Expect(b, ref p, ';');
                string name = ReadString(b, ref p);
                Expect(b, ref p, ';');
                int type = BitConverter.ToInt32(b, p); p += 4;
                Expect(b, ref p, ';');
                int size = BitConverter.ToInt32(b, p); p += 4;
                Expect(b, ref p, ';');
                byte[] data = new byte[size];
                Array.Copy(b, p, data, 0, size); p += size;
                Expect(b, ref p, ']');
                list.Add(new PolEntry { Key = key, ValueName = name, Type = type, Data = data });
            }
            return list;
        }

        public static void Write(string path, IEnumerable<PolEntry> entries)
        {
            string dir = Path.GetDirectoryName(path);
            if (!Directory.Exists(dir)) Directory.CreateDirectory(dir);
            using (MemoryStream ms = new MemoryStream())
            {
                ms.Write(BitConverter.GetBytes(Signature), 0, 4);
                ms.Write(BitConverter.GetBytes((uint)1), 0, 4);
                foreach (PolEntry e in entries)
                {
                    WriteChar(ms, '[');
                    WriteString(ms, e.Key);
                    WriteChar(ms, ';');
                    WriteString(ms, e.ValueName);
                    WriteChar(ms, ';');
                    ms.Write(BitConverter.GetBytes(e.Type), 0, 4);
                    WriteChar(ms, ';');
                    byte[] d = e.Data ?? new byte[0];
                    ms.Write(BitConverter.GetBytes(d.Length), 0, 4);
                    WriteChar(ms, ';');
                    ms.Write(d, 0, d.Length);
                    WriteChar(ms, ']');
                }
                File.WriteAllBytes(path, ms.ToArray());
            }
        }

        private static void Expect(byte[] b, ref int p, char c)
        {
            if (p + 2 > b.Length || BitConverter.ToChar(b, p) != c)
                throw new InvalidDataException("Malformed Registry.pol at offset " + p + " (expected '" + c + "')");
            p += 2;
        }

        private static string ReadString(byte[] b, ref int p)
        {
            int start = p;
            while (p + 2 <= b.Length && (b[p] != 0 || b[p + 1] != 0)) p += 2;
            string s = Encoding.Unicode.GetString(b, start, p - start);
            p += 2; // terminating null
            return s;
        }

        private static void WriteChar(Stream s, char c) { s.Write(BitConverter.GetBytes(c), 0, 2); }

        private static void WriteString(Stream s, string v)
        {
            byte[] d = Encoding.Unicode.GetBytes((v ?? string.Empty) + "\0");
            s.Write(d, 0, d.Length);
        }
    }
}
