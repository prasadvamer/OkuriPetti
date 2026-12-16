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
end
