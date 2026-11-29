defmodule TrackExperiment.Stats do
  @moduledoc """
  Pure statistics on plain float lists. No database access, no clock,
  and every resampling test is seeded, so the same inputs always produce
  the same readout.

  Naming follows `TradingCore.Stats`: `lcb90` / `lcb95` are
  **one-sided** bounds at that level. For `:p90` / `:p95` under the
  normal approximation the multiplier is exactly `TradingCore.Stats.z/1`
  (1.2816 / 1.645), so these numbers match the apps' existing reports.
  Other levels (Bonferroni-adjusted, Student's t) are computed here.

  Everything returns `nil` rather than `0.0` when a quantity isn't
  computable (n < 2, sd = 0 for a test statistic) — `0.0` would read as
  "just failed to clear a bar".
  """

  # ── descriptive ────────────────────────────────────────────────────

  @doc "Arithmetic mean, `nil` for an empty list."
  def mean([]), do: nil
  def mean(xs), do: Enum.sum(xs) / length(xs)

  @doc "Sample standard deviation (n − 1), `nil` when n < 2."
  def sd(xs) when length(xs) < 2, do: nil

  def sd(xs) do
    m = mean(xs)
    n = length(xs)
    :math.sqrt(Enum.reduce(xs, 0.0, fn x, acc -> acc + (x - m) * (x - m) end) / (n - 1))
  end

  @doc "Standard error of the mean, `nil` when n < 2."
  def se(xs) do
    case sd(xs) do
      nil -> nil
      s -> s / :math.sqrt(length(xs))
    end
  end

  @doc """
  Summary of a sample with its one-sided bounds at `level`:
  `%{n, mean, sd, lcb, ucb, q}`. `opts`: `:level` (`:p90` default),
  `:distribution` (`:z` default or `:t`), `:alpha` to override the
  level's alpha (used for Bonferroni).
  """
  def summary(xs, opts \\ []) do
    n = length(xs)
    m = mean(xs)
    s = sd(xs)
    q = critical(opts, n - 1)

    {lcb, ucb} =
      if s && q do
        half = q * s / :math.sqrt(n)
        {m - half, m + half}
      else
        {nil, nil}
      end

    %{n: n, mean: m, sd: s, lcb: lcb, ucb: ucb, q: q}
  end

  # The workspace's one-sided z constants, as `TradingCore.Stats.z/1`
  # defines them (1.2816 / 1.645, not the exact quantiles), so unadjusted
  # readouts reproduce the apps' existing reports. Inlined rather than
  # depending on trading_core: a path dep breaks hosts that fetch this
  # library by git into deps/. A test asserts they still match.
  @trading_core_z %{p90: 1.2816, p95: 1.645}

  @doc false
  def trading_core_z, do: @trading_core_z

  @doc """
  One-sided critical value for `opts` at `df` degrees of freedom.
  `nil` when `df < 1` under `:t`.
  """
  def critical(opts, df) do
    level = Keyword.get(opts, :level, :p90)
    dist = Keyword.get(opts, :distribution, :z)
    alpha = Keyword.get(opts, :alpha)

    case {dist, alpha} do
      {:z, nil} when is_map_key(@trading_core_z, level) -> Map.fetch!(@trading_core_z, level)
      {:z, nil} -> normal_quantile(1.0 - level_alpha(level))
      {:z, a} -> normal_quantile(1.0 - a)
      {:t, _} when df < 1 -> nil
      {:t, nil} -> t_quantile(1.0 - level_alpha(level), df)
      {:t, a} -> t_quantile(1.0 - a, df)
    end
  end

  @doc "One-sided alpha of a `:p90` / `:p95` / `:p975` level."
  def level_alpha(:p90), do: 0.10
  def level_alpha(:p95), do: 0.05
  # One-sided 97.5% — the lower (and, by symmetry, upper) end of a
  # two-sided 95% interval.
  def level_alpha(:p975), do: 0.025

  # ── paired / two-sample tests ──────────────────────────────────────

  @doc """
  Paired readout on per-session differences (arm − control): the
  `summary/2` fields plus `won / lost / tied` session counts and the
  one-sided p-value that the true mean difference is ≤ 0.
  """
  def paired(diffs, opts \\ []) do
    s = summary(diffs, opts)
    {won, lost, tied} = sign_counts(diffs)

    Map.merge(s, %{
      won: won,
      lost: lost,
      tied: tied,
      p_one_sided: one_sided_p(s.mean, s.sd, s.n, Keyword.get(opts, :distribution, :z))
    })
  end

  @doc """
  One-sided p-value for H0: mean ≤ 0 vs H1: mean > 0. `nil` when not
  computable (n < 2). With zero spread the evidence is degenerate but
  unambiguous: 0.0 when every value is positive, 1.0 otherwise.
  """
  def one_sided_p(nil, _sd, _n, _dist), do: nil
  def one_sided_p(_mean, nil, _n, _dist), do: nil
  def one_sided_p(mean, sd, _n, _dist) when sd == 0, do: if(mean > 0, do: 0.0, else: 1.0)

  def one_sided_p(mean, sd, n, dist) do
    stat = mean / (sd / :math.sqrt(n))

    case dist do
      :z -> 1.0 - normal_cdf(stat)
      :t -> 1.0 - t_cdf(stat, n - 1)
    end
  end

  @doc """
  Welch's unequal-variance comparison of two independent samples
  (`a` − `b`): `%{diff, se, df, t, p_one_sided, lcb, ucb}` at `opts`'
  level. `nil` fields when either sample has n < 2.
  """
  def welch(a, b, opts \\ []) do
    {na, nb} = {length(a), length(b)}
    {sa, sb} = {sd(a), sd(b)}

    if sa && sb && (sa > 0 or sb > 0) do
      va = sa * sa / na
      vb = sb * sb / nb
      se = :math.sqrt(va + vb)
      diff = mean(a) - mean(b)
      df = (va + vb) * (va + vb) / (va * va / (na - 1) + vb * vb / (nb - 1))
      t = diff / se
      q = critical(Keyword.put_new(opts, :distribution, :t), df)

      %{
        diff: diff,
        se: se,
        df: df,
        t: t,
        p_one_sided: 1.0 - t_cdf(t, df),
        lcb: diff - q * se,
        ucb: diff + q * se
      }
    else
      %{
        diff: safe_diff(mean(a), mean(b)),
        se: nil,
        df: nil,
        t: nil,
        p_one_sided: nil,
        lcb: nil,
        ucb: nil
      }
    end
  end

  defp safe_diff(nil, _), do: nil
  defp safe_diff(_, nil), do: nil
  defp safe_diff(a, b), do: a - b

  @doc """
  Counts of positive, negative and tied values. A value within
  `1e-12 × max(1, max |x|)` of zero is a tie: identical trades in two arms
  give float differences like 1e-17 from summation order, which are not
  wins or losses.
  """
  def sign_counts([]), do: {0, 0, 0}

  def sign_counts(xs) do
    eps = 1.0e-12 * max(1.0, xs |> Enum.map(&abs/1) |> Enum.max())

    Enum.reduce(xs, {0, 0, 0}, fn
      x, {w, l, t} when x > eps -> {w + 1, l, t}
      x, {w, l, t} when x < -eps -> {w, l + 1, t}
      _, {w, l, t} -> {w, l, t + 1}
    end)
  end

  @doc """
  Exact sign test on `won` vs `lost` (ties already dropped):
  `%{p_one_sided, p_two_sided}`, where one-sided is P(X ≥ won) under
  Binomial(won + lost, 0.5).
  """
  def sign_test(won, lost) do
    n = won + lost

    if n == 0 do
      %{p_one_sided: nil, p_two_sided: nil}
    else
      upper = binomial_tail(won, n, 0.5)
      lower = 1.0 - binomial_tail(won + 1, n, 0.5)
      %{p_one_sided: upper, p_two_sided: min(1.0, 2.0 * min(upper, lower))}
    end
  end

  @doc """
  Seeded percentile bootstrap of the mean: `%{p_le_zero, lcb}` where
  `p_le_zero` is the share of resampled means ≤ 0 and `lcb` the
  resampled mean at the lower `alpha` percentile.
  """
  def bootstrap_mean(xs, opts \\ [])

  def bootstrap_mean(xs, opts) when length(xs) < 2,
    do: %{p_le_zero: nil, lcb: nil, alpha: bootstrap_alpha(opts)}

  def bootstrap_mean(xs, opts) do
    resamples = Keyword.get(opts, :resamples, 10_000)
    alpha = bootstrap_alpha(opts)
    tuple = List.to_tuple(xs)
    n = tuple_size(tuple)
    state = seed_state(Keyword.get(opts, :seed, 1))

    {means, _} =
      Enum.map_reduce(1..resamples, state, fn _, st ->
        {sum, st} =
          Enum.reduce(1..n, {0.0, st}, fn _, {acc, s} ->
            {i, s} = :rand.uniform_s(n, s)
            {acc + elem(tuple, i - 1), s}
          end)

        {sum / n, st}
      end)

    sorted = Enum.sort(means)
    idx = max(0, min(resamples - 1, floor(alpha * resamples)))

    %{
      p_le_zero: Enum.count(means, &(&1 <= 0)) / resamples,
      lcb: Enum.at(sorted, idx),
      alpha: alpha
    }
  end

  defp bootstrap_alpha(opts),
    do: Keyword.get(opts, :alpha, level_alpha(Keyword.get(opts, :level, :p90)))

  @doc """
  Sign-flip permutation test of mean > 0 on paired differences
  (one-sided). Exact over all 2^n flips for n ≤ 16, otherwise a seeded
  Monte Carlo of `:resamples` flips. Returns `%{p_one_sided, exact}`.
  """
  def sign_flip(xs, opts \\ [])
  def sign_flip([], _opts), do: %{p_one_sided: nil, exact: true}

  def sign_flip(xs, opts) do
    n = length(xs)
    observed = Enum.sum(xs)
    abs_xs = Enum.map(xs, &abs/1)

    if n <= 16 do
      total = Integer.pow(2, n)

      hits =
        Enum.count(0..(total - 1), fn mask ->
          flipped_sum(abs_xs, mask) >= observed - 1.0e-12
        end)

      %{p_one_sided: hits / total, exact: true}
    else
      resamples = Keyword.get(opts, :resamples, 10_000)
      state = seed_state(Keyword.get(opts, :seed, 1))

      {hits, _} =
        Enum.reduce(1..resamples, {0, state}, fn _, {h, st} ->
          {sum, st} =
            Enum.reduce(abs_xs, {0.0, st}, fn x, {acc, s} ->
              {u, s} = :rand.uniform_s(2, s)
              {if(u == 1, do: acc + x, else: acc - x), s}
            end)

          {if(sum >= observed - 1.0e-12, do: h + 1, else: h), st}
        end)

      # +1 / +1: the observed assignment counts as one of the draws.
      %{p_one_sided: (hits + 1) / (resamples + 1), exact: false}
    end
  end

  defp flipped_sum(abs_xs, mask), do: flipped_sum(abs_xs, mask, 0.0)

  defp flipped_sum([], _mask, acc), do: acc

  defp flipped_sum([x | rest], mask, acc) do
    acc = if Bitwise.band(mask, 1) == 1, do: acc - x, else: acc + x
    flipped_sum(rest, Bitwise.bsr(mask, 1), acc)
  end

  defp seed_state(seed) when is_integer(seed),
    do: :rand.seed_s(:exsss, {seed, seed + 1, seed + 2})

  # ── multiple testing ───────────────────────────────────────────────

  @doc """
  Holm step-down adjusted p-values, in the input order. `nil` p-values
  pass through as `nil` and don't count towards the family size.
  """
  def holm(ps) do
    indexed = ps |> Enum.with_index() |> Enum.reject(fn {p, _} -> is_nil(p) end)
    k = length(indexed)

    {adjusted, _} =
      indexed
      |> Enum.sort_by(fn {p, _} -> p end)
      |> Enum.with_index()
      |> Enum.map_reduce(0.0, fn {{p, orig}, rank}, running_max ->
        adj = min(1.0, max(running_max, (k - rank) * p))
        {{orig, adj}, adj}
      end)

    lookup = Map.new(adjusted)
    ps |> Enum.with_index() |> Enum.map(fn {_, i} -> Map.get(lookup, i) end)
  end

  # ── screens ────────────────────────────────────────────────────────

  @doc """
  The luck count of a screen: with `n` candidates each passing by chance
  at rate `alpha`, how many passes are expected, and how surprising is
  `passed` (P(X ≥ passed) under Binomial(n, alpha)).
  """
  def luck(passed, n, alpha) do
    %{
      passed: passed,
      n: n,
      expected_by_luck: n * alpha,
      p_at_least: if(n > 0, do: binomial_tail(passed, n, alpha), else: nil)
    }
  end

  # ── planning ───────────────────────────────────────────────────────

  @doc """
  Sessions needed for the one-sided bound to clear `threshold`, if the
  mean and sd held at their current values:
  `ceil((q·sd / (mean − threshold))²)`. `nil` when the mean is not above
  the threshold (no sample size makes it clear).
  """
  def sessions_needed(mean, sd, q, threshold \\ 0.0)
  def sessions_needed(nil, _sd, _q, _t), do: nil
  def sessions_needed(_m, nil, _q, _t), do: nil
  def sessions_needed(_m, _sd, nil, _t), do: nil
  def sessions_needed(mean, _sd, _q, t) when mean <= t, do: nil
  def sessions_needed(_mean, sd, _q, _t) when sd == 0, do: 2

  def sessions_needed(mean, sd, q, t) do
    max(2, ceil(:math.pow(q * sd / (mean - t), 2)))
  end

  # ── distributions ──────────────────────────────────────────────────

  @doc "Standard normal CDF."
  def normal_cdf(x), do: 0.5 * (1.0 + :math.erf(x / :math.sqrt(2.0)))

  @doc "Standard normal quantile (inverse CDF), by bisection to 1e-10."
  def normal_quantile(p) when p > 0 and p < 1, do: bisect(&normal_cdf/1, p, -40.0, 40.0)

  @doc "Student's t CDF with `df` (may be fractional) degrees of freedom."
  def t_cdf(t, df) when df > 0 do
    x = df / (df + t * t)
    tail = 0.5 * incomplete_beta(x, df / 2.0, 0.5)
    if t >= 0, do: 1.0 - tail, else: tail
  end

  @doc "Student's t quantile, by bisection to 1e-10."
  def t_quantile(p, df) when p > 0 and p < 1 and df > 0 do
    bisect(&t_cdf(&1, df), p, -1.0e4, 1.0e4)
  end

  defp bisect(f, p, lo, hi) do
    Enum.reduce_while(1..200, {lo, hi}, fn _, {lo, hi} ->
      mid = (lo + hi) / 2.0

      cond do
        hi - lo < 1.0e-10 -> {:halt, {mid, mid}}
        f.(mid) < p -> {:cont, {mid, hi}}
        true -> {:cont, {lo, mid}}
      end
    end)
    |> then(fn {lo, hi} -> (lo + hi) / 2.0 end)
  end

  @doc "P(X ≥ k) for X ~ Binomial(n, p)."
  def binomial_tail(k, _n, _p) when k <= 0, do: 1.0
  def binomial_tail(k, n, _p) when k > n, do: 0.0

  def binomial_tail(k, n, p) do
    k..n
    |> Enum.reduce(0.0, fn i, acc -> acc + :math.exp(log_binom_pmf(i, n, p)) end)
    |> min(1.0)
  end

  defp log_binom_pmf(i, _n, p) when p == 0 do
    if i == 0, do: 0.0, else: -1.0e300
  end

  defp log_binom_pmf(i, n, p) when p == 1 do
    if i == n, do: 0.0, else: -1.0e300
  end

  defp log_binom_pmf(i, n, p) do
    log_gamma(n + 1) - log_gamma(i + 1) - log_gamma(n - i + 1) + i * :math.log(p) +
      (n - i) * :math.log(1 - p)
  end

  # Regularized incomplete beta I_x(a, b) — Numerical Recipes betai/betacf.
  defp incomplete_beta(x, _a, _b) when x <= 0, do: 0.0
  defp incomplete_beta(x, _a, _b) when x >= 1, do: 1.0

  defp incomplete_beta(x, a, b) do
    bt =
      :math.exp(
        log_gamma(a + b) - log_gamma(a) - log_gamma(b) + a * :math.log(x) +
          b * :math.log(1.0 - x)
      )

    if x < (a + 1.0) / (a + b + 2.0) do
      bt * beta_cf(x, a, b) / a
    else
      1.0 - bt * beta_cf(1.0 - x, b, a) / b
    end
  end

  defp beta_cf(x, a, b) do
    fpmin = 1.0e-300
    qab = a + b
    qap = a + 1.0
    qam = a - 1.0
    d0 = 1.0 - qab * x / qap
    d0 = if abs(d0) < fpmin, do: fpmin, else: d0
    d0 = 1.0 / d0

    Enum.reduce_while(1..300, {1.0, d0, d0}, fn m, {c, d, h} ->
      m2 = 2 * m
      aa = m * (b - m) * x / ((qam + m2) * (a + m2))
      d = clamp_tiny(1.0 + aa * d, fpmin)
      c = clamp_tiny(1.0 + aa / c, fpmin)
      d = 1.0 / d
      h = h * d * c
      aa = -(a + m) * (qab + m) * x / ((a + m2) * (qap + m2))
      d = clamp_tiny(1.0 + aa * d, fpmin)
      c = clamp_tiny(1.0 + aa / c, fpmin)
      d = 1.0 / d
      del = d * c
      h = h * del
      if abs(del - 1.0) < 3.0e-14, do: {:halt, {c, d, h}}, else: {:cont, {c, d, h}}
    end)
    |> elem(2)
  end

  defp clamp_tiny(v, fpmin), do: if(abs(v) < fpmin, do: fpmin, else: v)

  # Lanczos approximation (g = 7, n = 9).
  @lanczos [
    0.99999999999980993,
    676.5203681218851,
    -1259.1392167224028,
    771.32342877765313,
    -176.61502916214059,
    12.507343278686905,
    -0.13857109526572012,
    9.9843695780195716e-6,
    1.5056327351493116e-7
  ]

  @doc "Natural log of the gamma function for x > 0."
  def log_gamma(x) when x < 0.5 do
    :math.log(:math.pi() / abs(:math.sin(:math.pi() * x))) - log_gamma(1.0 - x)
  end

  def log_gamma(x) do
    x = x - 1.0
    [c0 | cs] = @lanczos

    a =
      cs
      |> Enum.with_index(1)
      |> Enum.reduce(c0, fn {c, i}, acc -> acc + c / (x + i) end)

    t = x + 7.5
    0.5 * :math.log(2 * :math.pi()) + (x + 0.5) * :math.log(t) - t + :math.log(a)
  end
end
