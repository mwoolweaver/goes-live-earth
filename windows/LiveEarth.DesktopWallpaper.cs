using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace LiveEarthV41
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct RECT
    {
        public int Left, Top, Right, Bottom;
    }

    internal enum DesktopWallpaperPosition
    {
        Center = 0, Tile = 1, Stretch = 2, Fit = 3, Fill = 4, Span = 5
    }

    [ComImport]
    [Guid("B92B56A9-8B55-4E14-9A89-0199BBB6F93B")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IDesktopWallpaper
    {
        void SetWallpaper(
            [MarshalAs(UnmanagedType.LPWStr)] string monitorID,
            [MarshalAs(UnmanagedType.LPWStr)] string wallpaper);

        [return: MarshalAs(UnmanagedType.LPWStr)]
        string GetWallpaper([MarshalAs(UnmanagedType.LPWStr)] string monitorID);

        [return: MarshalAs(UnmanagedType.LPWStr)]
        string GetMonitorDevicePathAt(uint monitorIndex);

        [return: MarshalAs(UnmanagedType.U4)]
        uint GetMonitorDevicePathCount();

        [PreserveSig]
        int GetMonitorRECT(
            [MarshalAs(UnmanagedType.LPWStr)] string monitorID,
            out RECT displayRect);

        void SetBackgroundColor([MarshalAs(UnmanagedType.U4)] uint color);
        [return: MarshalAs(UnmanagedType.U4)]
        uint GetBackgroundColor();
        void SetPosition([MarshalAs(UnmanagedType.I4)] DesktopWallpaperPosition position);
        [return: MarshalAs(UnmanagedType.I4)]
        DesktopWallpaperPosition GetPosition();
    }

    [ComImport]
    [Guid("C2CF3110-460E-4FC1-B9D0-8A1C0C9CC4BD")]
    internal class DesktopWallpaperClass { }

    public sealed class MonitorInfo
    {
        public int Index { get; set; }
        public string DevicePath { get; set; }
        public int Left { get; set; }
        public int Top { get; set; }
        public int Right { get; set; }
        public int Bottom { get; set; }
    }

    public static class JpegHeaderApi
    {
        private static bool IsSofMarker(byte marker)
        {
            switch (marker)
            {
                case 0xC0: case 0xC1: case 0xC2: case 0xC3:
                case 0xC5: case 0xC6: case 0xC7:
                case 0xC9: case 0xCA: case 0xCB:
                case 0xCD: case 0xCE: case 0xCF:
                    return true;
                default:
                    return false;
            }
        }

        private static int ReadUInt16BigEndian(BinaryReader reader)
        {
            int high = reader.ReadByte();
            int low = reader.ReadByte();
            return (high << 8) | low;
        }

        public static string GetGeometry(string path)
        {
            if (String.IsNullOrWhiteSpace(path))
                throw new ArgumentException("JPEG path is empty.", "path");

            using (var stream = new FileStream(
                path, FileMode.Open, FileAccess.Read, FileShare.Read,
                4096, FileOptions.SequentialScan))
            using (var reader = new BinaryReader(stream))
            {
                if (stream.Length < 4)
                    throw new InvalidDataException("JPEG file is too small to contain a valid header.");

                if (reader.ReadByte() != 0xFF || reader.ReadByte() != 0xD8)
                    throw new InvalidDataException("JPEG SOI marker is missing.");

                while (stream.Position < stream.Length)
                {
                    byte prefix = reader.ReadByte();
                    if (prefix != 0xFF)
                        throw new InvalidDataException(String.Format(
                            "Invalid JPEG marker prefix 0x{0:X2} at offset {1}.",
                            prefix, stream.Position - 1));

                    byte marker;
                    do
                    {
                        if (stream.Position >= stream.Length)
                            throw new EndOfStreamException("JPEG ended inside a marker prefix.");
                        marker = reader.ReadByte();
                    } while (marker == 0xFF);

                    if (marker == 0x00)
                        throw new InvalidDataException("Unexpected JPEG stuffed zero before scan data.");
                    if (marker == 0xDA)
                        throw new InvalidDataException("JPEG reached SOS before a supported SOF geometry marker.");
                    if (marker == 0xD9)
                        throw new InvalidDataException("JPEG reached EOI before a supported SOF geometry marker.");
                    if (marker == 0xD8)
                        throw new InvalidDataException("Unexpected nested JPEG SOI marker.");

                    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7))
                        continue;

                    if ((stream.Length - stream.Position) < 2)
                        throw new EndOfStreamException("JPEG ended before a segment length field.");

                    int segmentLength = ReadUInt16BigEndian(reader);
                    if (segmentLength < 2)
                        throw new InvalidDataException("JPEG segment has an invalid length.");

                    int payloadLength = segmentLength - 2;
                    if ((stream.Position + payloadLength) > stream.Length)
                        throw new InvalidDataException("JPEG segment extends beyond end of file.");

                    if (IsSofMarker(marker))
                    {
                        if (segmentLength < 8)
                            throw new InvalidDataException("JPEG SOF segment is too short.");

                        int precision = reader.ReadByte();
                        int height = ReadUInt16BigEndian(reader);
                        int width = ReadUInt16BigEndian(reader);
                        int components = reader.ReadByte();

                        if (precision <= 0 || width <= 0 || height <= 0 || components <= 0)
                            throw new InvalidDataException("JPEG SOF segment contains invalid geometry metadata.");

                        int expectedLength = 8 + (3 * components);
                        if (segmentLength != expectedLength)
                            throw new InvalidDataException(String.Format(
                                "JPEG SOF segment length {0} does not match component count {1}.",
                                segmentLength, components));

                        stream.Seek(-2, SeekOrigin.End);
                        if (reader.ReadByte() != 0xFF || reader.ReadByte() != 0xD9)
                            throw new InvalidDataException("JPEG EOI marker is missing.");

                        return String.Format("{0}x{1}", width, height);
                    }

                    if (payloadLength > 0)
                        stream.Seek(payloadLength, SeekOrigin.Current);
                }
            }

            throw new InvalidDataException("JPEG does not contain a supported SOF geometry marker.");
        }
    }

    public static class DesktopWallpaperApi
    {
        private const int S_OK = 0;
        private const int S_FALSE = 1;
        private const int E_FAIL = unchecked((int)0x80004005);

        private static IDesktopWallpaper Open()
        {
            return (IDesktopWallpaper)new DesktopWallpaperClass();
        }

        private static void Close(IDesktopWallpaper wallpaper)
        {
            if (wallpaper != null && Marshal.IsComObject(wallpaper))
                Marshal.FinalReleaseComObject(wallpaper);
        }

        public static MonitorInfo[] GetMonitors()
        {
            IDesktopWallpaper wallpaper = null;
            try
            {
                wallpaper = Open();
                uint count = wallpaper.GetMonitorDevicePathCount();
                var monitors = new List<MonitorInfo>((int)count);

                for (uint i = 0; i < count; i++)
                {
                    string path = wallpaper.GetMonitorDevicePathAt(i);
                    if (String.IsNullOrEmpty(path))
                        continue;

                    RECT rect;
                    int hr = wallpaper.GetMonitorRECT(path, out rect);

                    // Disconnected/ghost monitor paths remembered by Explorer
                    // can return S_FALSE, E_FAIL, or a zero-area RECT.
                    if (hr == S_FALSE || hr == E_FAIL)
                        continue;
                    if (hr < 0)
                        Marshal.ThrowExceptionForHR(hr);
                    if (hr != S_OK)
                        continue;
                    if (rect.Right <= rect.Left || rect.Bottom <= rect.Top)
                        continue;

                    monitors.Add(new MonitorInfo {
                        Index = (int)i,
                        DevicePath = path,
                        Left = rect.Left,
                        Top = rect.Top,
                        Right = rect.Right,
                        Bottom = rect.Bottom
                    });
                }
                return monitors.ToArray();
            }
            finally { Close(wallpaper); }
        }

        public static void Apply(string leftMonitor, string leftImage, string rightMonitor, string rightImage)
        {
            IDesktopWallpaper wallpaper = null;
            try
            {
                wallpaper = Open();
                wallpaper.SetPosition(DesktopWallpaperPosition.Fill);
                wallpaper.SetWallpaper(leftMonitor, leftImage);
                wallpaper.SetWallpaper(rightMonitor, rightImage);
            }
            finally { Close(wallpaper); }
        }
    }
}