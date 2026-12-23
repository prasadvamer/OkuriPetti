require_relative "disk"
require_relative "formats"

module OkuriPetti
  # How far a transfer is, how fast, and how long it still takes. With two decimals and the speed
  # the user sees that a large file moves, also on a slow network. The queue asks for the values
  # in a thread of its own.
  class Progress
    WINDOW = 15 # the speed is the average of the last seconds

    # The time that is left comes from a longer average and changes slowly, so that it counts down
    # and does not jump: by a tenth of itself, but at most by SLOWEST seconds.
    LONG_WINDOW = 30
    SLOWEST = 60
    FIRST = 5 # seconds without a time, because the start of a transfer says little
    QUIET = 10 # after so many seconds without news nobody knows how long it takes
    LONGEST = 100 * 3600 # more than this is no useful answer

    # size: nil when it is not known.
    def initialize(size, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @size = size if size&.positive?
      @clock = clock
      @seen = [] # [time, bytes]
      @lock = Mutex.new
    end

    # 100% would look finished, so it ends just before that.
    def bytes=(bytes)
      @lock.synchronize do
        now = @clock.call
        @seen.clear if @seen.any? && bytes < @seen.last[1] # it started again
        before = @seen.last&.first
        @seen << [now, bytes]
        @seen.shift while @seen.size > 2 && now - @seen[1][0] >= LONG_WINDOW
        @percent = [bytes * 100.0 / @size, 99.99].min if @size
        @left = before && @size && estimate(now - before)
      end
    end

    def percent=(percent)
      self.bytes = (@size.to_i * percent / 100).round
    end

    def started? = @seen.any?

    # "0.40%", or nil when the size is not known.
    def percent = @size && format("%.2f%%", @percent || 0)

    # The values for the formats "steps.downloading" and "steps.sending".
    def values
      @lock.synchronize do
        { percent: percent, done: Disk.human(started? ? @seen.last[1] : 0), total: @size && Disk.human(@size), speed: speed_line }
      end
    end

    # "2h 24m left", "5m left" or "10s left"
    def self.time_left(seconds)
      return Formats.text("speed.seconds", seconds: seconds.ceil.clamp(1..)) if seconds.ceil < 60

      hours, minutes = (seconds / 60.0).round.divmod(60)
      return Formats.text("speed.minutes", minutes: minutes) if hours.zero?

      Formats.text("speed.hours", hours: hours, minutes: (minutes if minutes.positive?))
    end

    private

    # "12 MB/s · 5m left", or nil when the speed is not known.
    def speed_line
      speed = speed(WINDOW)&.round or return
      left = seconds_left if speed.positive?
      Formats.text("speed.line", speed: "#{Disk.human(speed)}/s", left: left && Progress.time_left(left))
    end

    # The first value can be old bytes, from a transfer that goes on. So it needs two.
    def speed(window)
      return unless started?

      now, bytes = @seen.last
      start, before = @seen.reverse_each.find { |time,| now - time >= window } || @seen.first
      (bytes - before) / (now - start) if now > start
    end

    # passed: seconds since the last time.
    def estimate(passed)
      age = @seen.last[0] - @seen.first[0]
      speed = speed(LONG_WINDOW)
      return unless age >= FIRST && speed&.positive?

      fresh = (@size - @seen.last[1]).clamp(0..) / speed
      return fresh if @left.nil? || age < LONG_WINDOW

      slowness = [fresh / 10, SLOWEST].min
      return fresh if slowness <= passed

      expected = @left - passed
      expected + (fresh - expected) * passed / slowness
    end

    # Goes on counting between two values.
    def seconds_left
      quiet = @clock.call - @seen.last[0]
      return if @left.nil? || quiet > QUIET || @left > LONGEST

      [@left - quiet, 0].max
    end
  end
end
