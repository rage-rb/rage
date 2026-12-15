# frozen_string_literal: true

module Rage::Telemetry
  ##
  # The `Rage::Telemetry::Capacity` module exposes framework-owned runtime
  # state - metrics describing the server's current load and resource utilization
  # that cannot be derived from existing spans.
  #
  # Unlike spans, capacity metrics aren't tied to a specific operation or
  # event, they reflect the server state at the moment they are read, and
  # are meant to be sampled periodically rather than triggered by handlers.
  #
  # Combine with {Rage::Telemetry.every} to report a metric on a fixed
  # interval:
  #
  #     Rage::Telemetry.every(1000) do
  #       MyMetrics.gauge("server.queued_connections", Rage::Telemetry::Capacity.queued_connections)
  #     end
  #
  # @see Rage::Telemetry.every
  #
  module Capacity
    ##
    # A sampling window over the event loop utilization counters. Every window
    # keeps its own sample point, so several consumers can read utilization
    # independently without resetting each other's intervals.
    #
    # Use {Capacity.event_loop_utilization_window} to create one. Create one
    # window per consumer and keep it for the lifetime of that consumer - each
    # window is long-lived and registers a reactor startup callback.
    class EventLoopUtilizationWindow
      # whether the iodine ELU tracking flag was turned on; done once, when the
      # first window is created.
      @tracking_enabled = false

      class << self
        # @api private
        def enable_tracking
          return if @tracking_enabled

          @tracking_enabled = true
          Iodine::Perf.elu_enable_idle_time!
        end
      end

      def initialize
        # tracking has to be on before the first snapshot is taken
        self.class.enable_tracking
        reset_baseline

        # start the window when the reactor starts, so the first reading
        # doesn't cover the boot interval before the server runs.
        Iodine.on_state(:pre_start) { reset_baseline }
      end

      # Reports how busy the server's event loop has been since the previous
      # call to `sample` on this window: `0.0` means fully idle, `1.0` means
      # fully busy.
      #
      # A value around 1.0 on a mostly idle server, or a value that stays
      # close to 1.0 across a burst, is a sign the event loop can't keep up
      # with the traffic.
      #
      # The first call measures the interval since the window was created (or
      # since the reactor started, whichever is later). Returns `0.0` only when
      # there is no baseline to compare against: the snapshot wasn't available
      # when the window was created, or the process was forked.
      #
      # Returns `nil` once when the window can't be measured (a clock anomaly,
      # counters that moved backwards, or idle time that exceeds the window) -
      # the following call measures normally again.
      #
      # @return [Float, nil] a value in the `0.0..1.0` range, or `nil`
      def sample
        # forked workers restart the iodine counters, so the sample point
        # from the parent process is meaningless in the child.
        if @pid != Process.pid
          @pid = Process.pid
          @last_sample = nil
        end

        idle, elapsed = Iodine::Perf.elu_snapshot
        return nil if idle.nil?

        if @last_sample.nil?
          @last_sample = [idle, elapsed]
          return 0.0
        end

        diff_idle = idle - @last_sample[0]
        diff_elapsed = elapsed - @last_sample[1]
        @last_sample = [idle, elapsed]

        # The counters moved backwards or disagree with each other: this
        # window can't be measured. The saved sample now points to the
        # current moment, so the next call starts clean.
        return nil if diff_elapsed <= 0 || diff_idle < 0 || diff_idle > diff_elapsed

        1.0 - diff_idle.to_f / diff_elapsed
      end

      private

      def reset_baseline
        @pid = Process.pid
        idle, elapsed = Iodine::Perf.elu_snapshot
        @last_sample = idle.nil? ? nil : [idle, elapsed]
      end
    end

    class << self
      # Returns the number of established connections currently waiting in the
      # kernel accept queue for the server listening sockets. This is the
      # count of clients that have already completed the TCP handshake but
      # haven't yet been picked up by the application via `accept()`.
      #
      # A value that stays bigger than 0 is a sign the server isn't accepting
      # connections fast enough to keep up with incoming traffic.
      #
      # @raise [NotImplementedError] on non-Linux systems
      # @return [Integer] the accept-queue depth
      def queued_connections
        accept_queue_depth = Iodine::Perf.queued_connections
        raise NotImplementedError if accept_queue_depth.nil?

        accept_queue_depth
      end

      # Creates a window for measuring event loop utilization. Each window
      # tracks its own interval, so multiple consumers can sample independently.
      #
      # Create one window per consumer and keep it around for the lifetime of
      # that consumer; the first call also turns ELU tracking on.
      #
      #     window = Rage::Telemetry::Capacity.event_loop_utilization_window
      #     Rage::Telemetry.every(1000) do
      #       MyTelemetrySDK.report("event_loop_utilization", window.sample)
      #     end
      #
      # @return [EventLoopUtilizationWindow]
      def event_loop_utilization_window
        EventLoopUtilizationWindow.new
      end
    end
  end
end
