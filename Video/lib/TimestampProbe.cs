using System.Collections.Generic;
using System.Globalization;
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using System.Threading;

namespace EncodeRepair {
    // Both pipes must drain while ffprobe is running. Keep a diagnostic
    // excerpt even when a corrupt stream emits many megabytes of errors.
    public sealed class TimestampProbe : IDisposable {
        private readonly Process process;
        private readonly Task<string> diagnostics;
        private readonly int timeoutMs;

        public TimestampProbe(ProcessStartInfo info, int timeoutMs) {
            this.timeoutMs = timeoutMs;
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            process = Process.Start(info);
            diagnostics = Drain(process.StandardError);
        }

        private static async Task<string> Drain(StreamReader pipe) {
            const int limit = 8192;
            var text = new StringBuilder();
            char[] buffer = new char[4096];
            bool truncated = false;
            int n;
            while ((n = await pipe.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0) {
                int keep = Math.Min(n, limit - text.Length);
                text.Append(buffer, 0, keep);
                if (keep < n) truncated = true;
            }
            if (truncated) text.Append(" [diagnostics truncated]");
            return text.ToString();
        }

        // The deadline applies to a stalled pipe, never the total scan time.
        public string ReadLine() {
            var line = process.StandardOutput.ReadLineAsync();
            if (!line.IsCompleted && !line.Wait(timeoutMs))
                throw new TimeoutException("ffprobe stopped returning data.");
            return line.GetAwaiter().GetResult();
        }

        public void CheckExit(string label) {
            if (!process.WaitForExit(timeoutMs) || !diagnostics.Wait(timeoutMs))
                throw new TimeoutException(label + " timed out finishing ffprobe.");
            var errors = diagnostics.GetAwaiter().GetResult();
            if (process.ExitCode != 0 || !String.IsNullOrWhiteSpace(errors))
                throw new InvalidDataException(label + " failed (exit " + process.ExitCode + "). " + errors);
        }

        // Keep the high-volume CSV and cadence loops in managed code. Return only one
        // small result per stream to PowerShell. A timestamp belongs to the whole file.
        public Dictionary<string, StreamStats> ReadPackets(string label) {
            lastPacket = Environment.TickCount;
            var read = Task.Factory.StartNew(() => ParsePackets(label), CancellationToken.None,
                                             TaskCreationOptions.LongRunning, TaskScheduler.Default);
            // One blocking pipe reader per process. No task allocation for every packet.
            while (!read.IsCompleted) {
                int idle = unchecked(Environment.TickCount - lastPacket);
                if (idle >= timeoutMs)
                    throw new TimeoutException("ffprobe stopped returning packets.");
                try { read.Wait(timeoutMs - Math.Max(0, idle)); }
                catch (AggregateException) { break; } // unwrap below
            }
            var result = read.GetAwaiter().GetResult();
            CheckExit(label);
            foreach (var stream in result.Values) stream.Finish();
            return result;
        }

        private volatile int lastPacket;

        private Dictionary<string, StreamStats> ParsePackets(string label) {
            var streams = new Dictionary<string, StreamStats>();
            var types = new Dictionary<string, string>();
            string line;
            while ((line = process.StandardOutput.ReadLine()) != null) {
                lastPacket = Environment.TickCount;
                if (line.Length == 0) continue;
                string[] fields = line.Split(',');
                // ffprobe emits program records too. Only the top-level stream map is authoritative.
                if (fields[0] == "stream" && fields.Length >= 3) {
                    types[fields[1]] = fields[2];
                    continue;
                }
                if (fields[0] != "packet") continue;
                double pts, dts, duration;
                if (fields.Length < 5 || !Parse(fields[2], out pts)) continue;
                bool hasDts = Parse(fields[3], out dts);
                Parse(fields[4], out duration);
                StreamStats stream;
                if (!streams.TryGetValue(fields[1], out stream)) {
                    stream = new StreamStats();
                    streams.Add(fields[1], stream);
                }
                stream.Add(pts, duration, hasDts, dts);
            }
            foreach (var pair in streams) {
                string kind;
                if (!types.TryGetValue(pair.Key, out kind) || String.IsNullOrWhiteSpace(kind))
                    throw new InvalidDataException(label + ": no stream type for index " + pair.Key);
                pair.Value.Kind = kind;
            }
            return streams;
        }

        private static bool Parse(string text, out double value) {
            return double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value);
        }

        public sealed class StreamStats {
            private List<double> times = new List<double>();
            private List<double> durations = new List<double>();
            private double? previousDts;
            public string Kind;
            public int Packets, Gaps, CadenceShort, CadenceLong, TinyPts, TinyDts, DtsBackwards;
            public int PtsBackwards { get { return 0; } } // Presentation order is sorted below.
            public double FirstPts, LastPts, ApproxMissingSeconds, MaxGapSeconds, MaxDeltaSeconds;
            public double MinDeltaSeconds = double.PositiveInfinity;

            internal void Add(double pts, double duration, bool hasDts, double dts) {
                times.Add(pts);
                durations.Add(duration);
                Packets++;
                // DTS must remain in decode order, including across packets with missing DTS.
                if (hasDts) {
                    if (previousDts.HasValue) {
                        double delta = dts - previousDts.Value;
                        if (delta < 0) DtsBackwards++;
                        if (Math.Abs(delta) < 0.0005) TinyDts++;
                    }
                    previousDts = dts;
                }
            }

            internal void Finish() {
                // B-frames can arrive out of presentation order. Keep each duration with its PTS.
                double[] pts = times.ToArray(), dur = durations.ToArray();
                times = durations = null;
                Array.Sort(pts, dur);
                FirstPts = pts[0];
                LastPts = pts[pts.Length - 1];
                for (int i = 1; i < pts.Length; i++) {
                    double delta = pts[i] - pts[i - 1];
                    double expected = dur[i] > 0 ? dur[i] : (dur[i - 1] > 0 ? dur[i - 1] : 0.033367);
                    if (Math.Abs(delta) < 0.0005) { TinyPts++; continue; }
                    if (delta < MinDeltaSeconds) MinDeltaSeconds = delta;
                    if (delta > MaxDeltaSeconds) MaxDeltaSeconds = delta;
                    if (delta < expected - 0.0005) CadenceShort++;
                    else if (delta > expected + 0.0005 && delta <= 0.20) CadenceLong++;
                    if (delta > Math.Max(0.20, expected * 4)) {
                        Gaps++;
                        ApproxMissingSeconds += delta - expected;
                        if (delta > MaxGapSeconds) MaxGapSeconds = delta;
                    }
                }
            }
        }


        public void Dispose() {
            try {
                if (!process.HasExited) { process.Kill(); process.WaitForExit(5000); }
            } catch (InvalidOperationException) { /* exited concurrently */ }
            finally { process.Dispose(); }
        }
    }
}
