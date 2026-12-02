// WinWarden GUI view models. Compiled at runtime with Add-Type, so this file must stay C# 5
// (no string interpolation, nameof, expression-bodied members or auto-property initialisers).
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace WinWarden
{
    /// <summary>Dark/light window title bar (DWMWA_USE_IMMERSIVE_DARK_MODE = 20).</summary>
    public static class Native
    {
        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        public static void SetDarkTitleBar(IntPtr hwnd, bool dark)
        {
            int v = dark ? 1 : 0;
            try { DwmSetWindowAttribute(hwnd, 20, ref v, 4); } catch { }
        }
        /// <summary>Caption colour (DWMWA_CAPTION_COLOR = 35, Windows 11). colorRef = 0x00BBGGRR.</summary>
        public static void SetCaptionColor(IntPtr hwnd, int colorRef)
        {
            try { DwmSetWindowAttribute(hwnd, 35, ref colorRef, 4); } catch { }
        }
    }

    public abstract class Bindable : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        protected void Raise(string name)
        {
            PropertyChangedEventHandler h = PropertyChanged;
            if (h != null) h(this, new PropertyChangedEventArgs(name));
        }
    }

    /// <summary>One catalog item (tweak, repair or tool) as shown in the item lists.</summary>
    public class ItemVM : Bindable
    {
        public string Id { get; set; }
        public string Title { get; set; }
        public string Description { get; set; }
        public string Category { get; set; }
        public string CategoryTitle { get; set; }
        public string Group { get; set; }
        public string Kind { get; set; }
        public string Risk { get; set; }
        public bool Recommended { get; set; }
        public bool Supported { get; set; }
        public string UnsupportedReason { get; set; }
        public bool RequiresReboot { get; set; }
        public bool Reversible { get; set; }
        public string Warnings { get; set; }
        public string Details { get; set; }
        public string SearchText { get; set; }

        public bool IsTweak { get { return Kind == "Tweak"; } }
        public bool IsRunnable { get { return Kind != "Tweak"; } }
        public string RunLabel { get { return Kind == "Tool" ? "Open" : "Run"; } }
        public bool HasWarnings { get { return !string.IsNullOrEmpty(Warnings); } }
        public bool CanSelect { get { return Supported && Kind == "Tweak"; } }

        private bool _isSelected;
        public bool IsSelected
        {
            get { return _isSelected; }
            set { if (_isSelected != value) { _isSelected = value && CanSelect; Raise("IsSelected"); } }
        }

        private string _status = "...";
        public string Status
        {
            get { return _status; }
            set { if (_status != value) { _status = value; Raise("Status"); Raise("StatusText"); } }
        }
        public string StatusText
        {
            get
            {
                switch (_status)
                {
                    case "Applied": return "Applied";
                    case "NotApplied": return "Not applied";
                    case "Partial": return "Partial";
                    case "Unsupported": return "Unsupported";
                    case "Unknown": return "Unknown";
                    case "N/A": return Kind == "Tool" ? "Tool" : "Repair";
                    default: return _status;
                }
            }
        }

        private bool _showDetails;
        public bool ShowDetails
        {
            get { return _showDetails; }
            set { if (_showDetails != value) { _showDetails = value; Raise("ShowDetails"); } }
        }
    }

    /// <summary>Sidebar entry. Headers (Network, Tools) collapse their children.</summary>
    public class NavVM : Bindable
    {
        public string Key { get; set; }
        public string Label { get; set; }
        public string Glyph { get; set; }
        public string Parent { get; set; }
        public bool IsHeader { get; set; }
        public bool IsChild { get { return !string.IsNullOrEmpty(Parent); } }

        private bool _visible = true;
        public bool Visible { get { return _visible; } set { if (_visible != value) { _visible = value; Raise("Visible"); } } }

        private bool _expanded = true;
        public bool Expanded { get { return _expanded; } set { if (_expanded != value) { _expanded = value; Raise("Expanded"); Raise("Chevron"); } } }
        public string Chevron { get { return IsHeader ? (_expanded ? "\uE70D" : "\uE76C") : ""; } }

        private bool _showLabel = true;
        public bool ShowLabel { get { return _showLabel; } set { if (_showLabel != value) { _showLabel = value; Raise("ShowLabel"); Raise("HasBadge"); } } }

        private string _badge = "";
        public string Badge { get { return _badge; } set { if (_badge != value) { _badge = value ?? ""; Raise("Badge"); Raise("HasBadge"); } } }
        public bool HasBadge { get { return _showLabel && !string.IsNullOrEmpty(_badge); } }
    }

    /// <summary>A warning the user must acknowledge in the preview window.</summary>
    public class AckVM : Bindable
    {
        public string Title { get; set; }
        public string Risk { get; set; }
        public string Text { get; set; }
        private bool _ok;
        public bool Acknowledged { get { return _ok; } set { if (_ok != value) { _ok = value; Raise("Acknowledged"); } } }
    }

    /// <summary>Row of the app removal / install tables.</summary>
    public class AppVM : Bindable
    {
        public string Package { get; set; }
        public string Name { get; set; }
        public string Recommendation { get; set; }
        public string Category { get; set; }
        public bool Installed { get; set; }
        public string InstalledText { get { return Installed ? "yes" : "-"; } }
        public string Version { get; set; }
        private bool _sel;
        public bool IsSelected { get { return _sel; } set { if (_sel != value) { _sel = value; Raise("IsSelected"); } } }
    }
    /// <summary>Row of the privacy cleaner.</summary>
    public class CleanVM : Bindable
    {
        public string Id { get; set; }
        public string Group { get; set; }
        public string Name { get; set; }
        public int Items { get; set; }
        public double SizeMB { get; set; }
        public string Note { get; set; }
        public string Blocked { get; set; }
        public bool CanClean { get { return string.IsNullOrEmpty(Blocked); } }
        public string ItemsText { get { return Items < 0 ? "?" : Items.ToString(); } }
        private bool _sel;
        public bool IsSelected { get { return _sel; } set { if (_sel != value) { _sel = value && CanClean; Raise("IsSelected"); } } }
    }
}