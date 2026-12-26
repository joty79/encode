using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;

namespace EncodeRepair {
    // Keep the CSV loop, sorting and gap detection off the PowerShell pipeline
    // for long recordings. Preserve the same report as Get-MediaTimelineReport.
    public sealed class TimelineStream {
        public sealed class Gap {
            public double Before, After, Seconds;
        }

        public int PacketCount, MissingPts, MissingDts, NonIncreasingDts, DuplicatePts;
        public double CadenceSeconds, MaxHoldSeconds, GapExcessSeconds;
        public bool InsufficientTiming;
        public readonly List<Gap> Gaps = new List<Gap>();
        private List<double> times = new List<double>();
        private double? previousDts;

        public static Dictionary<int, TimelineStream> Read(TextReader reader, int[] indexes) {
            var streams = new Dictionary<int, TimelineStream>();
            foreach (int index in indexes) streams.Add(index, new TimelineStream());
            string line;
            while ((line = reader.ReadLine()) != null) {
                // Ignore ffprobe side-data rows. A packet with no PTS or DTS
                // still contributes to PacketCount and the missing counters.
                string[] parts = line.Split(',');
                int index;
                TimelineStream stream;
                if (parts.Length < 3 || !int.TryParse(parts[0], out index) ||
                    !streams.TryGetValue(index, out stream)) continue;
                stream.Add(parts[1], parts[2]);
            }
            foreach (var stream in streams.Values) stream.Finish();
            return streams;
        }

        private void Add(string ptsText, string dtsText) {
            PacketCount++;
            double pts, dts;
            if (double.TryParse(ptsText, NumberStyles.Float, CultureInfo.InvariantCulture, out pts))
                times.Add(pts);
            else MissingPts++;
            // DTS stays in arrival order, including across missing values.
            if (double.TryParse(dtsText, NumberStyles.Float, CultureInfo.InvariantCulture, out dts)) {
                if (previousDts.HasValue && dts <= previousDts.Value) NonIncreasingDts++;
                previousDts = dts;
            } else MissingDts++;
        }

        private void Finish() {
            times.Sort();
            double[] deltas = new double[Math.Max(0, times.Count - 1)];
            int count = 0;
            for (int i = 1; i < times.Count; i++) {
                double delta = times[i] - times[i-1];
                if (delta > 0) deltas[count++] = delta;
                else DuplicatePts++;
            }
            InsufficientTiming = count < 2;
            if (count > 0) {
                Array.Sort(deltas, 0, count);
                int middle = count / 2;
                CadenceSeconds = count % 2 == 0 ? (deltas[middle] + deltas[middle-1]) / 2 : deltas[middle];
            }
            double threshold = Math.Max(0.20, 4 * CadenceSeconds);
            for (int i = 1; i < times.Count; i++) {
                double delta = times[i] - times[i-1];
                if (delta > threshold) {
                    Gaps.Add(new Gap { Before = times[i-1], After = times[i], Seconds = delta });
                    GapExcessSeconds += delta - CadenceSeconds;
                    MaxHoldSeconds = Math.Max(MaxHoldSeconds, delta);
                }
            }
            times = null;
        }
    }
}
