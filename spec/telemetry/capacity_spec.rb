# frozen_string_literal: true

RSpec.describe Rage::Telemetry::Capacity do
  describe ".queued_connections" do
    before :all do
      skip("skipping queued_connections tests on Mac") if RUBY_PLATFORM =~ /darwin/
    end

    before do
      Fiber.set_scheduler(Rage::FiberScheduler.new)
    end

    after do
      Fiber.set_scheduler(nil)
    end

    it "reports the accept-queue depth of the server's listeners" do
      require "socket"

      s = TCPServer.new("127.0.0.1", 0)
      port = s.addr[1]
      s.close
      result = nil

      Iodine.workers = 1
      Iodine.on_state(:on_start) do
        Iodine.listen(port: port, handler: -> { [200, {}, ["ok"]] })
        socks = 5.times.map { TCPSocket.new("127.0.0.1", port) }
        Iodine.run { result = described_class.queued_connections }
        socks.each(&:close)
        Iodine.run { Iodine.stop }
      end
      Iodine.start

      expect(result).to eq(5)
    end

    it "is callable from within the reactor via .every" do
      require "socket"

      s = TCPServer.new("127.0.0.1", 0)
      port = s.addr[1]
      s.close
      result = nil

      Iodine.workers = 1
      Iodine.on_state(:on_start) do
        Iodine.listen(port: port, handler: -> { [200, {}, ["ok"]] })
        Rage::Telemetry.every(5) do
          Iodine.run { result = described_class.queued_connections }
          Iodine.stop
        end
        Iodine.run_after(200) { Iodine.stop }
      end
      Iodine.start

      expect(result).to be_a(Integer)
    end
  end

  describe ".event_loop_utilization_window" do
    let(:callbacks) { {} }

    def stub_snapshots(*snapshots)
      allow(Iodine::Perf).to receive(:elu_snapshot).and_return(*snapshots)
    end

    before do
      described_class::EventLoopUtilizationWindow.instance_variable_set(:@tracking_enabled, false)

      allow(Iodine::Perf).to receive(:elu_enable_idle_time!)
      # state callbacks persist across the whole rspec process, so capture
      # them instead of registering real ones.
      allow(Iodine).to receive(:on_state) { |state, &block| (callbacks[state] ||= []) << block }
    end

    after do
      described_class::EventLoopUtilizationWindow.instance_variable_set(:@tracking_enabled, false)
    end

    it "turns tracking on once, however many windows are created" do
      stub_snapshots([0, 0])

      described_class.event_loop_utilization_window
      described_class.event_loop_utilization_window

      expect(Iodine::Perf).to have_received(:elu_enable_idle_time!).once
    end

    it "returns a new window on every call" do
      stub_snapshots([0, 0])

      expect(described_class.event_loop_utilization_window).to be_a(described_class::EventLoopUtilizationWindow)
      expect(described_class.event_loop_utilization_window).not_to equal(described_class.event_loop_utilization_window)
    end

    describe "#sample" do
      it "measures the interval since the window was created" do
        stub_snapshots([0, 0], [30, 100])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to be_within(1e-9).of(0.7)
      end

      it "measures the interval since the previous sample" do
        stub_snapshots([0, 0], [30, 100], [50, 200])
        window = described_class.event_loop_utilization_window

        window.sample
        # idle 20 over elapsed 100
        expect(window.sample).to be_within(1e-9).of(0.8)
      end

      it "takes the baseline on the first sample when none was available at creation" do
        stub_snapshots([nil, nil], [10, 10], [20, 30])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to eq(0.0)
        # idle 10 over elapsed 20
        expect(window.sample).to be_within(1e-9).of(0.5)
      end

      it "returns nil when the snapshot is unavailable" do
        stub_snapshots([0, 0], [nil, nil])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to be_nil
      end

      it "returns nil once when the counters move backwards, then measures normally" do
        stub_snapshots([100, 100], [10, 20], [20, 40])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to be_nil
        expect(window.sample).to be_within(1e-9).of(0.5)
      end

      it "returns nil when no time has elapsed" do
        stub_snapshots([10, 100], [10, 100])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to be_nil
      end

      it "returns nil when idle time exceeds the window" do
        stub_snapshots([0, 0], [120, 100])
        window = described_class.event_loop_utilization_window

        expect(window.sample).to be_nil
      end

      it "keeps independent windows from resetting each other" do
        stub_snapshots([0, 0], [0, 0], [20, 100], [50, 100], [60, 200])
        first = described_class.event_loop_utilization_window
        second = described_class.event_loop_utilization_window

        expect(first.sample).to be_within(1e-9).of(0.8)
        expect(second.sample).to be_within(1e-9).of(0.5)
        # first window: idle 40 over elapsed 100 since its own last sample
        expect(first.sample).to be_within(1e-9).of(0.6)
      end

      it "starts a clean window after the process is forked" do
        allow(Process).to receive(:pid).and_return(100)
        stub_snapshots([500, 1000], [10, 20], [20, 40])
        window = described_class.event_loop_utilization_window

        # the child's counters restart, so the inherited sample point is meaningless
        allow(Process).to receive(:pid).and_return(200)

        expect(window.sample).to eq(0.0)
        expect(window.sample).to be_within(1e-9).of(0.5)
      end

      it "takes the baseline on the first post-fork sample that has a snapshot" do
        allow(Process).to receive(:pid).and_return(100)
        stub_snapshots([500, 1000])
        window = described_class.event_loop_utilization_window

        allow(Process).to receive(:pid).and_return(200)

        # the snapshot is unavailable in the child: no baseline yet
        stub_snapshots([nil, nil])
        expect(window.sample).to be_nil

        # the next available snapshot becomes the baseline
        stub_snapshots([10, 20])
        expect(window.sample).to eq(0.0)

        # and the following sample measures normally
        stub_snapshots([20, 40])
        expect(window.sample).to be_within(1e-9).of(0.5)
      end
    end

    describe "reactor start" do
      it "resets the window baseline when the reactor starts" do
        stub_snapshots([0, 0], [100, 100], [150, 200])
        window = described_class.event_loop_utilization_window

        callbacks.fetch(:pre_start).each(&:call)

        # idle 50 over elapsed 100; without the reset it would be 150 over 200
        expect(window.sample).to be_within(1e-9).of(0.5)
      end

      it "resets every window when the reactor starts" do
        stub_snapshots([0, 0], [0, 0], [100, 100], [100, 100], [150, 200], [160, 220])
        first = described_class.event_loop_utilization_window
        second = described_class.event_loop_utilization_window

        callbacks.fetch(:pre_start).each(&:call)

        # each window measures from the baseline its own callback took
        expect(first.sample).to be_within(1e-9).of(0.5)
        expect(second.sample).to be_within(1e-9).of(0.5)
      end
    end
  end

  describe "event loop utilization in a forked server" do
    def rage_lib
      File.expand_path("../../lib", __dir__)
    end

    def iodine_lib
      File.join(Gem.loaded_specs.fetch("rage-iodine").full_gem_path, "lib")
    end

    # Fresh process per server example: state callbacks persist across the
    # whole rspec process, and a stale one could stop a later server. The
    # server writes its result to ELU_OUT_PATH; output is captured for
    # failure reports.
    def fresh_capacity_server(pre_task_code, task_code)
      callback_code = <<~RUBY
        require "iodine"
        require "#{File.join(rage_lib, "rage/telemetry/capacity.rb")}"
        Iodine.workers = 2
        #{pre_task_code}
        Iodine.on_state(:on_start) do
          #{task_code}
        end
        Iodine.start
      RUBY
      out_path = File.join(Dir.tmpdir, "rage-elu-#{Process.pid}-#{rand(1e9)}.txt")
      output = IO.popen(
        [{ "ELU_OUT_PATH" => out_path }, RbConfig.ruby, "-I#{rage_lib}", "-I#{iodine_lib}", "-e", callback_code],
        err: [:child, :out],
        &:read
      )
      raise "capacity server run failed:\n#{output}" unless File.exist?(out_path)
      File.read(out_path)
    ensure
      File.delete(out_path) if out_path && File.exist?(out_path)
    end

    it "starts a clean window in forked workers and reports a busy loop while the reactor blocks" do
      base, blocked = fresh_capacity_server(<<~PRE, <<~TASK).split.map(&:to_f)
        window = Rage::Telemetry::Capacity.event_loop_utilization_window
        # age the parent's window before the workers fork
        sleep 0.6
        window.sample
      PRE
        Iodine.run do
          base = window.sample
          # Block the reactor: that time is active, not event provider idle.
          sleep 0.3
          blocked = window.sample
          File.write(ENV.fetch("ELU_OUT_PATH"), [base, blocked].map(&:to_s).join(" "))
          # we run inside a worker: ask the root process to shut the server
          # down (Iodine.stop from a worker would just respawn it).
          Process.kill("SIGINT", Process.ppid)
        end
      TASK

      # The parent aged its own window before forking: the worker must open
      # a fresh one (0.0 baseline) rather than comparing its restarted
      # counters against the inherited sample point (~1.0).
      expect(base).to eq(0.0)
      expect(blocked).to be_a(Float)
      expect(blocked).to be > 0.6
    end
  end
end
