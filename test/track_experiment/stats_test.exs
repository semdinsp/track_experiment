defmodule TrackExperiment.StatsTest do
  use ExUnit.Case, async: true

  alias TrackExperiment.Stats

  defp close?(a, b, tol \\ 1.0e-6), do: abs(a - b) < tol

  describe "descriptive" do
    test "mean and sample sd" do
      assert Stats.mean([1, 2, 3, 4]) == 2.5
      assert close?(Stats.sd([1, 2, 3, 4]), 1.2909944487)
      assert Stats.mean([]) == nil
      assert Stats.sd([1.0]) == nil
    end

    test "summary uses TradingCore's z for p90/p95 so readouts match the apps" do
      xs = [0.5, -0.2, 0.9, 0.1, 0.4]
      s = Stats.summary(xs, level: :p90)
      expected = Stats.mean(xs) - 1.2816 * Stats.sd(xs) / :math.sqrt(5)
      assert s.q == TradingCore.Stats.z(:p90)
      assert close?(s.lcb, expected, 1.0e-12)

      assert Stats.summary(xs, level: :p95).q == 1.645
    end

    test "the inlined z constants still match TradingCore.Stats.z/1" do
      for {level, z} <- Stats.trading_core_z(), do: assert(TradingCore.Stats.z(level) == z)
    end

    test "summary returns nil bounds rather than 0.0 when n < 2" do
      assert %{lcb: nil, ucb: nil, sd: nil} = Stats.summary([1.0])
    end
  end

  describe "distributions" do
    test "normal quantile" do
      assert close?(Stats.normal_quantile(0.95), 1.6448536, 1.0e-6)
      assert close?(Stats.normal_quantile(0.5), 0.0, 1.0e-9)
    end

    test "t quantile against table values" do
      assert close?(Stats.t_quantile(0.975, 10), 2.2281389, 1.0e-5)
      assert close?(Stats.t_quantile(0.95, 5), 2.0150484, 1.0e-5)
      assert close?(Stats.t_quantile(0.90, 9), 1.3830287, 1.0e-5)
    end

    test "t cdf is symmetric and inverts the quantile" do
      assert close?(Stats.t_cdf(2.2281389, 10), 0.975, 1.0e-6)
      assert close?(Stats.t_cdf(-1.5, 7) + Stats.t_cdf(1.5, 7), 1.0, 1.0e-12)
    end

    test "log gamma" do
      assert close?(Stats.log_gamma(5), :math.log(24), 1.0e-10)
      assert close?(Stats.log_gamma(0.5), :math.log(:math.sqrt(:math.pi())), 1.0e-10)
    end

    test "binomial tail" do
      assert close?(Stats.binomial_tail(9, 10, 0.5), 11 / 1024, 1.0e-12)
      assert Stats.binomial_tail(0, 10, 0.3) == 1.0
      assert Stats.binomial_tail(11, 10, 0.3) == 0.0
    end
  end

  describe "tests" do
    test "paired adds sign counts and a one-sided p" do
      p = Stats.paired([1.0, 2.0, -0.5, 0.0, 1.5])
      assert {p.won, p.lost, p.tied} == {3, 1, 1}
      assert p.p_one_sided > 0 and p.p_one_sided < 0.5
    end

    test "one_sided_p with zero spread is 0.0 for an all-positive sample, 1.0 otherwise" do
      assert Stats.paired([1.0, 1.0, 1.0]).p_one_sided == 0.0
      assert Stats.paired([0.0, 0.0, 0.0]).p_one_sided == 1.0
      assert Stats.paired([-1.0, -1.0]).p_one_sided == 1.0
      assert Stats.paired([1.0]).p_one_sided == nil
    end

    test "t-distribution summary uses n - 1 degrees of freedom" do
      xs = [0.5, -0.2, 0.9, 0.1, 0.4, 0.3]
      s = Stats.summary(xs, level: :p90, distribution: :t)
      q = Stats.t_quantile(0.90, 5)
      assert close?(s.q, q, 1.0e-9)
      assert close?(s.lcb, Stats.mean(xs) - q * Stats.sd(xs) / :math.sqrt(6), 1.0e-9)
      assert %{lcb: nil, q: nil} = Stats.summary([1.0], distribution: :t)
    end

    test "bootstrap labels the alpha it used" do
      assert %{alpha: 0.025} = Stats.bootstrap_mean([0.1, 0.2, 0.3], resamples: 200, alpha: 0.025)
      assert %{alpha: 0.10, lcb: nil} = Stats.bootstrap_mean([0.1])
    end

    test "exact sign test" do
      r = Stats.sign_test(9, 1)
      assert close?(r.p_one_sided, 11 / 1024, 1.0e-12)
      assert close?(r.p_two_sided, 22 / 1024, 1.0e-12)
      assert Stats.sign_test(0, 0).p_one_sided == nil
    end

    test "welch" do
      w = Stats.welch([1, 2, 3, 4, 5], [2, 4, 6, 8, 10])
      assert close?(w.diff, -3.0)
      assert close?(w.se, :math.sqrt(2.5), 1.0e-9)
      assert close?(w.df, 6.25 / 1.0625, 1.0e-9)
      assert w.p_one_sided > 0.9
    end

    test "sign-flip is exact for small n" do
      assert %{p_one_sided: p, exact: true} = Stats.sign_flip([1.0, 2.0, 3.0])
      assert close?(p, 1 / 8)
    end

    test "sign-flip Monte Carlo is seeded and reproducible" do
      xs = Enum.map(1..20, &(&1 / 10 - 0.6))
      a = Stats.sign_flip(xs, resamples: 2000, seed: 7)
      assert a == Stats.sign_flip(xs, resamples: 2000, seed: 7)
      refute a.exact
    end

    test "bootstrap is seeded and reproducible" do
      xs = [0.3, 0.1, 0.5, 0.2, 0.4, 0.6]
      a = Stats.bootstrap_mean(xs, resamples: 1000, seed: 3)
      assert a == Stats.bootstrap_mean(xs, resamples: 1000, seed: 3)
      assert a.p_le_zero == 0.0
      assert a.lcb > 0
    end

    test "holm step-down" do
      assert Stats.holm([0.01, 0.04, 0.03]) |> Enum.map(&Float.round(&1, 10)) == [
               0.03,
               0.06,
               0.06
             ]

      assert Stats.holm([nil, 0.02]) == [nil, 0.02]
    end

    test "luck count" do
      l = Stats.luck(2, 14, 0.05)
      assert close?(l.expected_by_luck, 0.7)
      assert l.p_at_least > 0.1 and l.p_at_least < 0.2
    end

    test "sessions needed" do
      assert Stats.sessions_needed(0.1, 0.5, 1.2816) == 42
      assert Stats.sessions_needed(-0.1, 0.5, 1.2816) == nil
      assert Stats.sessions_needed(nil, 0.5, 1.2816) == nil
    end
  end
end
