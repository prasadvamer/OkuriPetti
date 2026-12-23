require_relative "disk"

module OkuriPetti
  # How far a transfer is, and how fast. With two decimals and the speed the user sees that
  # a large file moves, also on a slow network.
  class Progress
    WINDOW = 15 # the speed is the average of the last seconds

    # size: nil when it is not known.
    def initialize(size, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @size = size if size&.positive?
      @clock = clock
      @seen = [] # [time, bytes]
    end

    # 100% would look finished, so it ends just before that.
    def bytes=(bytes)
      now = @clock.call
      @seen.clear if @seen.any? && bytes < @seen.last[1] # it started again
      @seen << [now, bytes]
      @seen.shift while @seen.size > 2 && now - @seen[1][0] >= WINDOW
      @percent = [bytes * 100.0 / @size, 99.99].min if @size
    end

    def percent=(percent)
      self.bytes = (@size.to_i * percent / 100).round
    end

    def started? = @seen.any?

    # "0.40%", or nil when the size is not known.
    def percent = @size && format("%.2f%%", @percent || 0)

    # The values for the formats "steps.downloading" and "steps.sending".
    def values
      { percent: percent, done: Disk.human(started? ? @seen.last[1] : 0), total: @size && Disk.human(@size),
        speed: speed && "#{Disk.human(speed)}/s" }
    end

    private

    # The first value can be old bytes, from a transfer that goes on. So it needs two.
    def speed
      return unless started?

      (start, before), (now, bytes) = @seen.first, @seen.last
      ((bytes - before) / (now - start)).round if now > start
    end
  end
end
