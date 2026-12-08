// PReg v1. Keep C# 5 compatibility for Windows PowerShell Add-Type.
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
        private const uint Signature = 0x67655250;
        private static readonly Encoding Utf16 = new UnicodeEncoding(false, false, true);

        private static byte[] Snapshot(string path)
        {
            try { return File.ReadAllBytes(path); }
            catch (FileNotFoundException) { return null; }
            catch (DirectoryNotFoundException) { return null; }
        }

        public static List<PolEntry> Read(string path) { return Parse(Snapshot(path)); }

        private static List<PolEntry> Parse(byte[] b)
        {
            List<PolEntry> entries = new List<PolEntry>();
            if (b == null || b.Length == 0) return entries; // missing or 0-byte file: no policies yet
            if (b.Length < 8 || BitConverter.ToUInt32(b, 0) != Signature || BitConverter.ToUInt32(b, 4) != 1)
                throw new InvalidDataException("Invalid Registry.pol header or unsupported version");
            int p = 8;
            while (p < b.Length)
            {
                Expect(b, ref p, '[');
                string key = ReadString(b, ref p);
                Expect(b, ref p, ';');
                string name = ReadString(b, ref p);
                Expect(b, ref p, ';');
                int type = ReadNumber(b, ref p);
                Expect(b, ref p, ';');
                int size = ReadNumber(b, ref p);
                Expect(b, ref p, ';');
                if (size < 0 || size > b.Length - p - 2) throw Malformed(p);
                byte[] data = new byte[size];
                Array.Copy(b, p, data, 0, size); p += size;
                Expect(b, ref p, ']');
                entries.Add(new PolEntry { Key = key, ValueName = name, Type = type, Data = data });
            }
            return entries;
        }

        private static InvalidDataException Malformed(int p)
        { return new InvalidDataException("Malformed Registry.pol at offset " + p); }

        private static int ReadNumber(byte[] b, ref int p)
        {
            if (b.Length - p < 4) throw Malformed(p);
            int n = BitConverter.ToInt32(b, p); p += 4; return n;
        }

        private static void Expect(byte[] b, ref int p, char c)
        {
            if (b.Length - p < 2 || BitConverter.ToChar(b, p) != c) throw Malformed(p);
            p += 2;
        }

        private static string ReadString(byte[] b, ref int p)
        {
            int start = p;
            while (b.Length - p >= 2 && (b[p] != 0 || b[p + 1] != 0)) p += 2;
            if (b.Length - p < 2) throw Malformed(start);
            string text;
            try { text = Utf16.GetString(b, start, p - start); }
            catch (DecoderFallbackException) { throw Malformed(start); }
            p += 2; return text;
        }

        private static void Validate(PolEntry e)
        {
            if (e == null || e.Key == null || e.Key.IndexOf('\0') >= 0 || (e.ValueName != null && e.ValueName.IndexOf('\0') >= 0))
                throw new InvalidDataException("Invalid policy key or value name");
        }

        private static byte[] Serialize(IEnumerable<PolEntry> entries)
        {
            using (MemoryStream stream = new MemoryStream())
            using (BinaryWriter w = new BinaryWriter(stream))
            {
                w.Write(Signature); w.Write(1);
                foreach (PolEntry e in entries)
                {
                    Validate(e);
                    w.Write(Utf16.GetBytes("[" + e.Key + "\0;" + e.ValueName + "\0;"));
                    w.Write(e.Type); w.Write((ushort)';');
                    byte[] data = e.Data ?? new byte[0];
                    w.Write(data.Length); w.Write((ushort)';'); w.Write(data); w.Write((ushort)']');
                }
                return stream.ToArray();
            }
        }

        private static bool Equal(byte[] a, byte[] b)
        {
            if (a == null || b == null) return a == b;
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        private static bool Publish(string path, byte[] before, byte[] after)
        {
            if (Equal(before, after)) return false;
            string dir = Path.GetDirectoryName(Path.GetFullPath(path));
            Directory.CreateDirectory(dir);
            string stage = Path.Combine(dir, Guid.NewGuid().ToString("N") + ".tmp");
            FileStream stageStream = new FileStream(stage, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            bool published = false;
            try
            {
                using (stageStream) { stageStream.Write(after, 0, after.Length); stageStream.Flush(true); }
                if (!Equal(before, Snapshot(path))) throw new IOException("Registry.pol changed during update");
                if (before == null) File.Move(stage, path);
                else File.Replace(stage, path, null);
                published = true;
                return true;
            }
            finally { if (!published) File.Delete(stage); }
        }

        public static void Write(string path, IEnumerable<PolEntry> entries)
        {
            byte[] before = Snapshot(path);
            Parse(before); // Never replace an unrecognized or damaged policy file.
            Publish(path, before, Serialize(entries));
        }

        private static void Edit(List<PolEntry> list, PolEntry edit, bool remove)
        {
            Validate(edit);
            string name = edit.ValueName ?? "";
            int first = -1;
            for (int i = list.Count - 1; i >= 0; i--)
            {
                PolEntry e = list[i];
                if (String.Equals(e.Key, edit.Key, StringComparison.OrdinalIgnoreCase) &&
                    (String.Equals(e.ValueName, name, StringComparison.OrdinalIgnoreCase) ||
                     String.Equals(e.ValueName, "**del." + name, StringComparison.OrdinalIgnoreCase)))
                { first = i; list.RemoveAt(i); }
            }
            if (!remove) list.Insert(first < 0 ? list.Count : first, edit);
        }

        public static bool Update(string path, IEnumerable<PolEntry> upserts, IEnumerable<PolEntry> removals)
        {
            byte[] before = Snapshot(path);
            List<PolEntry> list = Parse(before);
            foreach (PolEntry e in removals) Edit(list, e, true);
            foreach (PolEntry e in upserts) Edit(list, e, false);
            if (before == null && list.Count == 0) return false;
            return Publish(path, before, Serialize(list));
        }
    }
}
