require_relative "test_helper"
require_relative "../lib/okuripetti/progress"

class ProgressTest < Minitest::Test
  def progress(size) = OkuriPetti::Progress.new(size, clock: -> { @now })

  def test_percent_and_speed
    @now = 100.0
    sending = progress(4_500_000_000)
    assert_equal({ percent: "0.00%", done: "0 B", total: "4.5 GB", speed: nil }, sending.values)
    sending.percent = 0.4
    assert_equal({ percent: "0.40%", done: "18 MB", total: "4.5 GB", speed: nil }, sending.values)
    @now += 3
    sending.percent = 1.2
    assert_equal({ percent: "1.20%", done: "54 MB", total: "4.5 GB", speed: "12 MB/s" }, sending.values)
    sending.percent = 100
    assert_equal "99.99%", sending.percent
  end

  def test_the_speed_is_that_of_the_last_seconds
    loading = progress(nil)
    [0, 90_000_000, 90_000_000, 90_000_000].each_with_index do |bytes, index|
      @now = index * 15.0
      loading.bytes = bytes
    end
    assert_equal({ percent: nil, done: "90 MB", total: nil, speed: "0 B/s" }, loading.values)
  end

  def test_starts_again
    loading = progress(nil)
    [[0.0, 500], [3.0, 100], [6.0, 400]].each { |now, bytes| @now = now; loading.bytes = bytes }
    assert_equal ["400 B", "100 B/s"], loading.values.values_at(:done, :speed)
  end

  # moves: [seconds, bytes per second], one value every 3 seconds. Returns the end of each speed line.
  def move(loading, *moves)
    @now ||= 0.0
    @bytes ||= 0
    moves.flat_map do |seconds, speed|
      (seconds / 3).times.map do
        @now += 3
        loading.bytes = @bytes += speed * 3
        loading.values[:speed].to_s[/· (.*)/, 1]
      end
    end
  end

  def test_time_left_counts_down
    assert_equal [nil, nil, "21s left", "18s left", "15s left", "12s left", "9s left", "6s left", "3s left", "1s left"],
                 move(progress(30_000_000), [30, 1_000_000])
    @now = @bytes = nil
    assert_equal ["5m left", "4m left", "3m left", "2m left", "1m left"],
                 move(progress(330_000_000), [330, 1_000_000]).compact.grep(/m left/).uniq
    @now = @bytes = nil
    assert_equal "2h 24m left", move(progress(4_350_000_000), [60, 500_000]).last
  end

  def test_time_left_does_not_jump_with_the_speed
    loading = progress(4_000_000_000)
    move(loading, [60, 500_000])
    minutes = 20.times.flat_map { move(loading, [6, 340_000], [6, 660_000]) }.map { |text| text[/(\d+)h/, 1].to_i * 60 + text[/(\d+)m/, 1].to_i }
    assert_operator minutes.each_cons(2).map { |one, two| (one - two).abs }.max, :<=, 2
    assert_in_delta (4_000_000_000 - @bytes) / 500_000 / 60, minutes.last, 8
  end

  def test_no_time_left_when_nobody_can_know_it
    assert_equal [nil], move(progress(nil), [60, 1_000_000]).uniq # no size
    @now = @bytes = nil
    assert_equal [nil], move(progress(4_000_000_000), [60, 10_000]).uniq # 111 hours
    @now = @bytes = nil
    loading = progress(400_000_000)
    assert_equal "6m left", move(loading, [60, 1_000_000]).last
    @now += 9 # no news
    assert_equal "1.0 MB/s · 6m left", loading.values[:speed]
    @now += 2
    assert_equal "1.0 MB/s", loading.values[:speed]
    assert_nil move(loading, [60, 0]).last
    assert_equal "0 B/s", loading.values[:speed]
  end

  def test_time_left_goes_on_between_two_values
    loading = progress(100_000_000)
    move(loading, [60, 1_000_000])
    @now += 4
    assert_equal "1.0 MB/s · 36s left", loading.values[:speed]
  end

  def test_the_text_of_the_time
    { 0 => "1s", 0.2 => "1s", 9.1 => "10s", 59 => "59s", 59.5 => "1m", 89 => "1m", 300 => "5m", 3569 => "59m", 3571 => "1h",
      3660 => "1h 1m", 8640 => "2h 24m" }.each do |seconds, text|
      assert_equal "#{text} left", OkuriPetti::Progress.time_left(seconds), seconds
    end
  end
end
