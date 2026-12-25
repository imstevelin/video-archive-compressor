namespace VideoArchive;

// Projects run in sequence, with a separate worker limit for each project.
internal sealed class BatchTiming
{
    private sealed record Item(Job Job, Guid Project, int Lanes, string Kind, double Weight)
    {
        public double? Started { get; set; }
    }

    private readonly Dictionary<Guid, Item> items = [];
    private readonly Dictionary<string, Sample> completed = [];

    private readonly record struct Sample(double Expected, double Actual)
    {
        public Sample Add(double work, double elapsed)
        {
            if (work <= 0 || elapsed <= 0) return this;
            var weight = Math.Min(work, 300);
            var decay = Expected > 900 ? 900 / Expected : 1;
            return new(Expected * decay + weight, Actual * decay + weight * Math.Clamp(elapsed / work, .01, 30));
        }

        // A small prior limits the effect of startup overhead on a large queue.
        public double Factor => (Actual + 5) / (Expected + 5);
    }

    public void Add(Job job, Guid project, int lanes, string kind, double weight) =>
        items.Add(job.Id, new(job, project, lanes, kind, weight));

    public void Start(Job job, double now) => items[job.Id].Started = now;

    public void Finish(Job job, double now)
    {
        var item = items[job.Id];
        if (job.State == JobState.Completed && item.Started is double start)
            completed[item.Kind] = completed.GetValueOrDefault(item.Kind).Add(item.Weight, now - start);
        item.Started = null;
    }

    public double Remaining(double now)
    {
        var live = new Dictionary<string, Sample>(completed);
        foreach (var item in items.Values)
        {
            if (item.Started is not double start || item.Job.State != JobState.Waiting ||
                now - start < 5 || item.Job.Progress < .05) continue;
            live[item.Kind] = live.GetValueOrDefault(item.Kind).Add(item.Weight * item.Job.Progress, now - start);
        }

        var projects = new Dictionary<Guid, (double Average, double Longest)>();
        foreach (var item in items.Values)
        {
            if (item.Job.State != JobState.Waiting) continue;
            var seconds = item.Weight * (1 - item.Job.Progress) * live.GetValueOrDefault(item.Kind).Factor;
            var (average, longest) = projects.GetValueOrDefault(item.Project);
            projects[item.Project] = (average + seconds / item.Lanes, Math.Max(longest, seconds));
        }
        return projects.Values.Sum(p => Math.Max(p.Average, p.Longest));
    }
}
