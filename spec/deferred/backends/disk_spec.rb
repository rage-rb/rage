# frozen_string_literal: true

RSpec.describe Rage::Deferred::Backends::Disk do
  let(:storage_path) { Pathname.new(Dir.mktmpdir) }
  let(:prefix) { "test_prefix" }
  let(:fsync_frequency) { 100 }
  let(:adopt_orphaned_tasks) { true }
  let(:backend) { described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:) }
  let(:tasks_storage) { backend.instance_variable_get(:@tasks_storage) }

  after do
    FileUtils.remove_entry(storage_path)
  end

  def wal_record(task_id, task, publish_at: nil)
    wal_record_from_marshal_data(task_id, Marshal.dump(task), publish_at:)
  end

  def wal_record_from_marshal_data(task_id, marshal_data, publish_at: nil)
    entry = "add:#{task_id}:#{publish_at || 0}:#{marshal_data.dump}"
    "#{Zlib.crc32(entry).to_s(16).rjust(8, "0")}:#{entry}\n"
  end

  def wal_remove_record(task_id)
    entry = "rem:#{task_id}"
    "#{Zlib.crc32(entry).to_s(16).rjust(8, "0")}:#{entry}\n"
  end

  # a write that stopped halfway: the record without its last bytes and its newline
  def unfinished_record(task_id, task)
    wal_record(task_id, task).chomp.byteslice(0...-4)
  end

  describe "#initialize" do
    it "creates the storage path if it doesn't exist" do
      nested_path = storage_path.join("a/b")
      expect(nested_path).not_to exist

      described_class.new(path: nested_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)

      expect(nested_path).to exist
    end

    it "creates a storage file if none exist" do
      backend
      expect(storage_path.glob("#{prefix}0-*").size).to eq(1)
    end

    it "fsyncs the directory after creating both files" do
      directory = instance_double(File)
      allow(File).to receive(:open).and_call_original
      expect(File).to receive(:open).with(storage_path, File::RDONLY).twice.and_yield(directory)
      expect(directory).to receive(:fsync).twice

      backend
    end
  end

  describe "#add_task" do
    let(:task) { double("Rage::Deferred::Task") }
    let(:publish_at) { Time.now.to_i }
    let(:task_id) { "custom_task_id" }

    it "adds a task with a custom task ID" do
      backend.add_task(task, publish_at: publish_at, task_id: task_id)
      expect(backend.pending_tasks.map(&:first)).to include(task_id)
    end

    it "adds a task with an auto-generated task ID" do
      task_id = backend.add_task(task, publish_at: publish_at)
      expect(backend.pending_tasks.map(&:first)).to include(task_id)
    end
  end

  describe "#flush_tasks" do
    it "syncs the WAL, then its directory" do
      backend
      wal_path = storage_path.glob("#{prefix}0-*").first
      task_id = backend.add_task("buffered-context", publish_at: nil)
      fsynced = []
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |original|
        fsynced << original.receiver.path
        original.call
      end

      backend.flush_tasks

      aggregate_failures do
        expect(fsynced).to eq([wal_path.to_s, storage_path.to_s])
        expect(wal_path.binread).to include(task_id)
      end
    end

    context "when the fsync timer runs next" do
      it "still fsyncs the WAL" do
        fsync_timer = nil
        allow(Iodine).to receive(:run_every).and_call_original
        allow(Iodine).to receive(:run_every).with(fsync_frequency) { |*, &block| fsync_timer = block }
        backend
        wal_path = storage_path.glob("#{prefix}0-*").first
        backend.add_task("buffered-context", publish_at: nil)
        backend.flush_tasks
        fsynced = []
        allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |original|
          fsynced << original.receiver.path
          original.call
        end

        fsync_timer.call

        expect(fsynced).to eq([wal_path.to_s])
      end
    end
  end

  describe "#remove_task" do
    let(:task) { double("Rage::Deferred::Task") }
    let(:task_id) { backend.add_task(task) }

    it "removes a task by its ID" do
      backend.remove_task(task_id)
      expect(backend.pending_tasks.map(&:first)).not_to include(task_id)
    end
  end

  describe "#pending_tasks" do
    let(:task) { "Rage::Deferred::Task" }
    let(:publish_at) { Time.now.to_i }

    before do
      backend.add_task(task, publish_at: publish_at)
    end

    it "returns a list of pending tasks" do
      pending_tasks = backend.pending_tasks
      expect(pending_tasks.size).to eq(1)
      expect(pending_tasks.first[1]).to eq(task)
    end

    it "handles corrupted entries gracefully" do
      tasks_storage.instance_variable_get(:@storage).write("corrupted_entry\n")
      expect { backend.pending_tasks }.not_to raise_error
    end

    context "when a task fails to load with a TypeError" do
      it "returns the other tasks" do
        stub_const("StoredStruct", Struct.new(:a))
        backend.add_task(StoredStruct.new(1))
        # the struct got another member after the task was stored
        stub_const("StoredStruct", Struct.new(:a, :b))

        expect(backend.pending_tasks.map { |_, pending_task| pending_task }).to eq([task])
      end
    end
  end

  describe "#rotate_storage" do
    let(:task) { double("Rage::Deferred::Task") }
    let(:task_id) { backend.add_task(task) }

    before do
      task_id
      tasks_storage.instance_variable_set(:@should_rotate, true)
    end

    it "rotates the storage when conditions are met" do
      backend.remove_task(task_id)
      expect(storage_path.glob("#{prefix}0-*").size).to eq(2)
    end

    it "ignores missing old storage files during async cleanup" do
      scheduled_cleanups = []
      allow(Iodine).to receive(:run_after) { |_, &block| scheduled_cleanups << block }

      old_storage = tasks_storage.instance_variable_get(:@storage)

      backend.remove_task(task_id)
      File.unlink(old_storage.path)

      expect(scheduled_cleanups.size).to eq(1)
      expect { scheduled_cleanups.first.call }.not_to raise_error
    end
  end

  describe "On Startup" do
    let(:task) { double("Rage::Deferred::Task") }
    let(:future_timestamps) { (1..20).to_a.map { Time.now.to_i + rand(1_000..10_000) } }

    it "With storage file containing timestamps in the future." do
      file = storage_path.join("#{prefix}0-#{Time.now.strftime("%Y%m%d")}-#{Process.pid}-#{rand(0x100000000).to_s(36)}")
      storage = file.open("a+b").tap { |f| f.flock(File::LOCK_EX) }

      future_timestamps.each_with_index do |future_timestamp, i|
        task_id_base = "#{future_timestamp}-#{Process.pid}-#{i}"
        serialized = Marshal.dump(["ClockTimeSkew", {}, { name: "ClockFutureTask#{i}" }, [], "req_id", {}]).dump
        entry = "add:#{task_id_base}:-1:#{serialized}"
        crc = Zlib.crc32(entry).to_s(16).rjust(8, "0")
        storage.write("#{crc}:#{entry}\n")
      end

      storage.flock(File::LOCK_UN)

      backend = described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)
      task_id = backend.add_task(task)

      expect(task_id.split("-").first.to_i).to be > future_timestamps.max
    end

    it "With multiple recovered storage files with varying timestamps." do
      future_timestamps.each_slice(5).each do |timestamps|
        recovered_file = storage_path.join("#{prefix}0-#{Time.now.strftime("%Y%m%d")}-#{Process.pid}-#{rand(0x100000000).to_s(36)}")
        recovered_storage = recovered_file.open("a+b").tap { |f| f.flock(File::LOCK_EX) }

        timestamps.each_with_index do |future_timestamp, i|
          task_id_base = "#{future_timestamp}-#{Process.pid}-#{i}"
          serialized = Marshal.dump(["ClockTimeSkew", {}, { name: "ClockFutureTask#{i}" }, [], "req_id", {}]).dump
          entry = "add:#{task_id_base}:0:#{serialized}"
          crc = Zlib.crc32(entry).to_s(16).rjust(8, "0")
          recovered_storage.write("#{crc}:#{entry}\n")
        end
        recovered_storage.flock(File::LOCK_UN)
      end

      backend = described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)
      task_id = backend.add_task(task)

      expect(task_id.split("-").first.to_i).to be > future_timestamps.max
    end

    it "With a recovered storage file already removed before async cleanup." do
      scheduled_cleanups = []
      recovered_storage = instance_double(File, path: storage_path.join("missing-recovered-storage"), close: nil)

      allow(Iodine).to receive(:run_after) { |_, &block| scheduled_cleanups << block }
      allow(recovered_storage).to receive(:rewind)
      allow(recovered_storage).to receive(:read).with(262_144).and_return(nil)

      tasks_storage.instance_variable_set(:@recovered_storages, [recovered_storage])
      backend.pending_tasks

      expect(scheduled_cleanups.size).to eq(1)
      expect { scheduled_cleanups.first.call }.not_to raise_error
    end

    it "With empty storage file." do
      before_init = Time.now.to_i
      task_id = backend.add_task(task)
      expect(task_id.split("-").first.to_i).to be >= before_init + 1
    end

    it "With only rem entries in a storage file." do
      past_timestamps = (1..20).to_a.map { Time.now.to_i - rand(1_000..10_000) }
      file = storage_path.join("#{prefix}0-#{Time.now.strftime("%Y%m%d")}-#{Process.pid}-#{rand(0x100000000).to_s(36)}")
      storage = file.open("a+b").tap { |f| f.flock(File::LOCK_EX) }

      past_timestamps.each_with_index do |timestamp, i|
        task_id = "#{timestamp}-#{Process.pid}-#{i}"
        entry = "rem:#{task_id}"
        crc = Zlib.crc32(entry).to_s(16).rjust(8, "0")
        storage.write("#{crc}:#{entry}\n")
      end

      storage.flock(File::LOCK_UN)
      before_init = Time.now.to_i

      backend = described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)
      task_id = backend.add_task(task)

      expect(task_id.split("-").first.to_i).to be >= before_init + 1
    end

    context "when the taken-over WAL ends with an unfinished record" do
      it "cuts it before the first append" do
        complete_records = wal_record("1733650000-123-1", "task-1") + wal_record("1733650000-123-2", "task-2")
        wal_path = storage_path.join("#{prefix}0-a")
        wal_path.binwrite(complete_records + unfinished_record("1733650000-123-3", "task-3"))

        new_task_id = backend.add_task("task-4")
        pending_task_ids = backend.pending_tasks.map(&:first)

        aggregate_failures do
          expect(pending_task_ids).to contain_exactly("1733650000-123-1", "1733650000-123-2", new_task_id)
          expect(wal_path.binread).to eq(complete_records + wal_record(new_task_id, "task-4"))
        end
      end
    end

    context "when a recovered WAL ends with an unfinished record" do
      it "copies only its complete records" do
        main_records = wal_record("1733650000-123-1", "task-1")
        complete_records = wal_record("1733650000-123-2", "task-2")
        next_wal_records = wal_record("1733650000-123-4", "task-4")
        # `glob` sorts by name, so `a` is the main WAL, and `b` is copied before `c`
        main_wal_path = storage_path.join("#{prefix}0-a")
        main_wal_path.binwrite(main_records)
        storage_path.join("#{prefix}0-b").binwrite(complete_records + unfinished_record("1733650000-123-3", "task-3"))
        storage_path.join("#{prefix}0-c").binwrite(next_wal_records)

        pending_task_ids = backend.pending_tasks.map(&:first)

        aggregate_failures do
          expect(pending_task_ids).to contain_exactly("1733650000-123-1", "1733650000-123-2", "1733650000-123-4")
          expect(main_wal_path.binread).to eq(main_records + complete_records + next_wal_records)
        end
      end
    end

    context "when another process holds a WAL that ends with an unfinished record" do
      it "leaves that WAL unchanged" do
        wal_contents = wal_record("1733650000-123-1", "task-1") + unfinished_record("1733650000-123-2", "task-2")
        wal_path = storage_path.join("#{prefix}0-a")
        wal_path.binwrite(wal_contents)
        # a second open file description conflicts with this lock, as another process does
        owner = wal_path.open("a+b").tap { |f| f.flock(File::LOCK_EX) }

        backend

        expect(wal_path.binread).to eq(wal_contents)
      ensure
        owner&.close
      end
    end
  end

  describe "#start" do
    let(:source_path) { storage_path.join("#{prefix}0-orphan") }
    let(:adopted) { [] }
    let(:chosen_worker) { true }
    # the blocks of the 30-second timers that the backend started
    let(:scan_timers) { [] }

    before do
      allow(Fiber).to receive(:schedule) { |&block| block.call }
      allow(Fiber).to receive(:pause)
      allow(Iodine).to receive(:stopping?).and_return(false)
      allow(Iodine).to receive(:run_every).and_call_original
      allow(Iodine).to receive(:run_every).with(30_000) { |_interval, &scan| scan_timers << scan }
      allow(Rage::Internal).to receive(:pick_a_worker) { |**, &block| block.call if chosen_worker }

      # the main WAL exists before the orphan WAL appears, as in a running worker
      backend.start { |tasks| adopted << tasks }
      adopted.clear # drop the batch of boot recovery, which is empty here
    end

    # the timer fires
    def adopt
      scan_timers.each(&:call)
    end

    def wal_count
      storage_path.glob("#{prefix}0-*").size
    end

    context "when the storage holds tasks at boot" do
      it "yields them at once" do
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        new_worker_backend = described_class.new(path: storage_path, prefix:, fsync_frequency:, adopt_orphaned_tasks:)

        expect { |block| new_worker_backend.start(&block) }.to yield_with_args([["1733650000-123-1", "task-1", nil]])
      end
    end

    context "in the worker chosen to scan" do
      it "starts one 30-second scan timer" do
        aggregate_failures do
          expect(Rage::Internal).to have_received(:pick_a_worker).with(purpose: "deferred-adoption").once
          expect(scan_timers.size).to eq(1)
        end
      end
    end

    context "in a worker not chosen to scan" do
      let(:chosen_worker) { false }

      it "starts no scan timer" do
        expect(scan_timers).to be_empty
      end
    end

    context "when adoption is off" do
      let(:adopt_orphaned_tasks) { false }

      it "starts no scan timer" do
        aggregate_failures do
          expect(scan_timers).to be_empty
          expect(Rage::Internal).not_to have_received(:pick_a_worker)
        end
      end

      it "yields the tasks of every orphan WAL at boot" do
        storage_path.join("#{prefix}0-orphan-1").binwrite(wal_record("1733650000-123-1", "task-1"))
        storage_path.join("#{prefix}0-orphan-2").binwrite(wal_record("1733650000-123-2", "task-2"))
        new_worker_backend = described_class.new(path: storage_path, prefix:, fsync_frequency:, adopt_orphaned_tasks:)

        expect { |block| new_worker_backend.start(&block) }.to yield_with_args(
          contain_exactly(["1733650000-123-1", "task-1", nil], ["1733650000-123-2", "task-2", nil])
        )
      end
    end

    context "when an orphan WAL exists" do
      let(:publish_at) { Time.now.to_i + 60 }

      before do
        source_path.binwrite(
          wal_record("1733650000-123-1", "task-1") +
          wal_record("1733650000-123-2", "task-2", publish_at:) +
          wal_remove_record("1733650000-123-1") +
          wal_record("1733650000-123-3", "task-3")
        )

        adopt
      end

      it "yields each live task once" do
        expect(adopted).to match([
          contain_exactly(["1733650000-123-2", "task-2", publish_at], ["1733650000-123-3", "task-3", nil])
        ])
      end

      it "copies the live tasks into the main WAL" do
        expect(backend.pending_tasks).to contain_exactly(
          ["1733650000-123-2", "task-2", publish_at],
          ["1733650000-123-3", "task-3", nil]
        )
      end

      it "deletes the orphan WAL" do
        expect(source_path).not_to exist
      end
    end

    context "when another process holds an orphan WAL" do
      let(:held_path) { storage_path.join("#{prefix}0-held") }
      let(:held_contents) { wal_record("1733650000-456-1", "held-task") }

      it "adopts only the WALs it can lock" do
        held_path.binwrite(held_contents)
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        # a second open file description conflicts with this lock, as another process does
        owner = held_path.open("r+b").tap { |f| f.flock(File::LOCK_EX) }

        adopt

        aggregate_failures do
          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
          expect(held_path.binread).to eq(held_contents)
        end
      ensure
        owner&.close
      end
    end

    context "when syncing the copy raises" do
      # more than one batch of 100 records, so the adoption pauses after it has written a batch
      let(:source_records) { (1..101).map { |i| wal_record("1733650000-123-#{i}", "task-#{i}") }.join }
      let(:other_fiber_task_ids) { [] }

      before do
        source_path.binwrite(source_records)
        # other fibers run while the adoption pauses, and they enqueue tasks
        allow(Fiber).to receive(:pause) { other_fiber_task_ids << backend.add_task("other-fiber-task") }
      end

      def adopt_with_failing_fsync
        allow_any_instance_of(File).to receive(:fsync).and_raise(Errno::ENOSPC)
        adopt
        allow_any_instance_of(File).to receive(:fsync).and_call_original
      end

      it "holds the source for a retry without yielding its tasks" do
        adopt_with_failing_fsync
        other_process = source_path.open("r+b")

        aggregate_failures do
          expect(adopted).to be_empty
          expect(other_process.flock(File::LOCK_EX | File::LOCK_NB)).to be(false)
        end
      ensure
        other_process&.close
      end

      it "keeps the records that other fibers wrote" do
        adopt_with_failing_fsync

        aggregate_failures do
          expect(other_fiber_task_ids).not_to be_empty
          expect(backend.pending_tasks.map(&:first)).to include(*other_fiber_task_ids)
        end
      end

      it "does not count the source's tasks" do
        # a task that takes the WAL over the size limit
        big_task_id = backend.add_task("x" * described_class::TasksStorage::DEFAULT_STORAGE_SIZE_LIMIT)
        adopt_with_failing_fsync
        expect(other_fiber_task_ids).not_to be_empty

        # the WAL rotates when no immediate task is left
        expect {
          [big_task_id, *other_fiber_task_ids].each { |task_id| backend.remove_task(task_id) }
        }.to change { wal_count }.by(1)
      end
    end

    context "when the adopted tasks take the WAL over the size limit" do
      it "rotates only after the last immediate task is removed" do
        own_task_id = backend.add_task("own-task")
        source_path.binwrite(
          wal_record("1733650000-123-1", "x" * described_class::TasksStorage::DEFAULT_STORAGE_SIZE_LIMIT) +
          wal_record("1733650000-123-2", "task-2")
        )
        adopt

        [own_task_id, "1733650000-123-1"].each { |task_id| backend.remove_task(task_id) }
        expect(wal_count).to eq(1)

        backend.remove_task("1733650000-123-2")
        expect(wal_count).to eq(2)
      end
    end

    context "when a task fails to load" do
      let(:loadable_record) { wal_record("1733650000-123-1", "task-1") }
      # Marshal data of an object of the class RemovedTask, which does not exist (ArgumentError)
      let(:removed_class_record) { wal_record_from_marshal_data("1733650000-123-2", "\x04\bo:\x10RemovedTask\x00".b) }

      it "logs the task" do
        source_path.binwrite(loadable_record + removed_class_record)

        expect { adopt }.to output(/1733650000-123-2/).to_stdout
      end

      it "adopts the other tasks" do
        source_path.binwrite(loadable_record + removed_class_record)

        adopt

        aggregate_failures do
          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
          expect(source_path).not_to exist
        end
      end

      context "with a TypeError" do
        it "adopts the other tasks" do
          stub_const("AdoptedStruct", Struct.new(:a))
          marshal_data = Marshal.dump(AdoptedStruct.new(1))
          # the struct got another member after the task was stored
          stub_const("AdoptedStruct", Struct.new(:a, :b))
          source_path.binwrite(loadable_record + wal_record_from_marshal_data("1733650000-123-2", marshal_data))

          adopt

          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
        end
      end

      context "with a NameError" do
        it "adopts the other tasks" do
          stub_const("AdoptedTaskWithLoad", Class.new {
            def _dump(_level) = ""

            def self._load(_data) = MissingDependency.new
          })
          marshal_data = Marshal.dump(AdoptedTaskWithLoad.new)
          source_path.binwrite(loadable_record + wal_record_from_marshal_data("1733650000-123-2", marshal_data))

          adopt

          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
        end
      end
    end

    context "when a failed source fails again" do
      let(:clock) { [1_000.0] }
      let(:attempt_times) { [] }

      before do
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { clock[0] }
        allow(Fiber).to receive(:schedule) do |&block|
          attempt_times << clock[0] - 1_000
          block.call
        end
      end

      def scan_at(seconds)
        clock[0] = 1_000.0 + seconds
        adopt
      end

      it "waits twice as long before each retry, up to 5 minutes" do
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        allow_any_instance_of(File).to receive(:fsync).and_raise(Errno::ENOSPC)

        [0, 59, 60, 179, 180, 419, 420, 719, 720, 1019, 1020].each { |seconds| scan_at(seconds) }

        expect(attempt_times).to eq([0, 60, 180, 420, 720, 1020])
      end

      it "forgets a path whose open failed once the file is gone" do
        # opening a directory for writing raises EISDIR
        source_path.mkdir
        opened_paths = []
        allow(File).to receive(:open).and_wrap_original do |original, path, *args, **kwargs, &block|
          opened_paths << path.to_s
          original.call(path, *args, **kwargs, &block)
        end

        scan_at(0)
        scan_at(30)
        source_path.rmdir
        [60, 90, 180].each { |seconds| scan_at(seconds) }

        expect(opened_paths.count(source_path.to_s)).to eq(2)
      end
    end

    context "when the orphan WAL ends with an unfinished record" do
      it "keeps the records written after the adoption replayable" do
        source_path.binwrite(wal_record("1733650000-123-1", "task-1") + unfinished_record("1733650000-123-2", "task-2"))

        expect { adopt }.not_to output(/corrupted/).to_stdout
        new_task_id = backend.add_task("task-3")

        aggregate_failures do
          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
          expect(backend.pending_tasks.map(&:first)).to contain_exactly("1733650000-123-1", new_task_id)
        end
      end
    end

    context "when no orphan WAL exists" do
      it "starts no fiber" do
        held_path = storage_path.join("#{prefix}0-held")
        held_path.binwrite(wal_record("1733650000-456-1", "held-task"))
        # a second open file description conflicts with this lock, as another worker does
        owner = held_path.open("r+b").tap { |f| f.flock(File::LOCK_EX) }

        adopt

        expect(Fiber).not_to have_received(:schedule)
      ensure
        owner&.close
      end
    end

    context "when Iodine is stopping before a scan" do
      it "starts no adoption" do
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        allow(Iodine).to receive(:stopping?).and_return(true)

        adopt

        expect(Fiber).not_to have_received(:schedule)
      end
    end

    context "when Iodine starts stopping during an adoption" do
      it "adopts no further WAL" do
        # `glob` sorts by name, so `a` is adopted before `b`
        first_path = storage_path.join("#{prefix}0-a")
        second_path = storage_path.join("#{prefix}0-b")
        first_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        second_path.binwrite(wal_record("1733650000-123-2", "task-2"))
        # the timer checks once, then the adoption checks before each WAL
        allow(Iodine).to receive(:stopping?).and_return(false, false, true)

        adopt

        aggregate_failures do
          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
          expect(second_path.binread).to eq(wal_record("1733650000-123-2", "task-2"))
        end
      end
    end

    context "when the orphan WAL holds more records than one batch" do
      before(:all) do
        Fiber.set_scheduler(Rage::FiberScheduler.new)
      end

      after(:all) do
        Fiber.set_scheduler(nil)
      end

      it "lets other fibers run before the adoption ends" do
        allow(Fiber).to receive(:schedule).and_call_original
        allow(Fiber).to receive(:pause).and_call_original
        source_path.binwrite((1..150).map { |i| wal_record("1733650000-123-#{i}", "task-#{i}") }.join)

        within_reactor do
          # the scan runs on the root fiber, as in the timer callback
          Iodine.defer { adopt }
          Iodine.defer { Fiber.schedule { adopted << :other_fiber } }

          50.times do
            break if adopted.any?(Array)
            sleep 0.1
          end

          -> { expect(adopted).to match([:other_fiber, an_instance_of(Array)]) }
        rescue => e
          -> { raise e }
        end
      end
    end

    context "when a task removal comes during an adoption" do
      it "holds the rotation back until a later removal" do
        # an immediate task that takes the WAL over the size limit
        big_task_id = backend.add_task("x" * described_class::TasksStorage::DEFAULT_STORAGE_SIZE_LIMIT)
        adopted_task_ids = (1..101).map { |i| "1733650000-123-#{i}" }
        source_path.binwrite(adopted_task_ids.map { |task_id| wal_record(task_id, "task") }.join)
        removed = false
        # the big task finishes while the adoption pauses
        allow(Fiber).to receive(:pause) do
          backend.remove_task(big_task_id) unless removed
          removed = true
        end

        adopt
        expect(wal_count).to eq(1)

        adopted_task_ids.each { |task_id| backend.remove_task(task_id) }
        expect(wal_count).to eq(2)
      end
    end

    context "when a scan starts while an adoption runs" do
      it "takes no WAL" do
        new_wal_path = storage_path.join("#{prefix}0-new")
        new_wal_contents = wal_record("1733650000-456-1", "new-task")
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        scanned = false
        # the adoption pauses, a new orphan WAL appears, and the timer starts the next scan
        allow(Fiber).to receive(:pause) do
          next if scanned
          scanned = true
          new_wal_path.binwrite(new_wal_contents)
          adopt
        end

        adopt

        aggregate_failures do
          expect(adopted).to eq([[["1733650000-123-1", "task-1", nil]]])
          expect(new_wal_path).to exist
          expect(Fiber).to have_received(:schedule).once
        end
      end
    end

    context "when a listed WAL is gone before the open" do
      it "skips it without an error" do
        gone_path = storage_path.join("#{prefix}0-gone")
        allow(storage_path).to receive(:glob).and_wrap_original { |original, *args| original.call(*args) + [gone_path] }

        aggregate_failures do
          expect { adopt }.not_to output.to_stdout
          expect(gone_path).not_to exist
          expect(Fiber).not_to have_received(:schedule)
        end
      end
    end

    context "when another process deletes a WAL between the open and the lock" do
      it "skips the WAL" do
        source_path.binwrite(wal_record("1733650000-123-1", "task-1"))
        # a second open file description conflicts with this lock, as another server's adopter does
        owner = source_path.open("r+b").tap { |f| f.flock(File::LOCK_EX) }
        allow(File).to receive(:open).and_wrap_original do |original, path, *args, **kwargs, &block|
          file = original.call(path, *args, **kwargs, &block)
          if path.to_s == source_path.to_s
            # the other adopter ends: it deletes the WAL, then closes it, which frees the lock
            source_path.unlink
            owner.close
          end
          file
        end

        adopt

        aggregate_failures do
          expect(owner).to be_closed
          expect(Fiber).not_to have_received(:schedule)
        end
      ensure
        owner&.close
      end
    end
  end

  describe "dead tasks" do
    let(:exception) { RuntimeError.new("boom") }
    let(:context) { ["SendWelcomeEmail", [], {}, 0] }
    let(:dead_tasks_path) { storage_path.join("#{prefix}dead_tasks-0") }
    let(:tmp_storage_path) { Pathname("#{dead_tasks_path}.tmp") }
    let(:lock_path) { storage_path.join("#{prefix}dead_tasks.lock") }
    let(:dead_tasks_storage) { backend.instance_variable_get(:@dead_tasks_storage) }

    def add_dead_task(task_id, exception = self.exception, context: self.context, attempts: 3)
      backend.add_dead_task(task_id, context, exception, task_class: "SendWelcomeEmail", attempts:)
    end

    def raised_exception(message = "boom")
      raise message
    rescue => e
      e
    end

    def stored_entries
      dead_tasks_path.binread.each_line.map do |line|
        crc, op, id, payload = line.chomp.split(":", 4)
        { line:, crc:, op:, id:, payload:, expected_crc: Zlib.crc32("#{op}:#{id}:#{payload}").to_s(16).rjust(8, "0") }
      end
    end

    def stored_records
      stored_entries.map { |entry| Marshal.load(entry[:payload].undump) }
    end

    describe "#initialize" do
      it "creates an empty live store and a lock file" do
        backend

        expect(dead_tasks_path).to exist
        expect(dead_tasks_path.size).to eq(0)
        expect(lock_path).to exist
      end

      it "does not truncate an existing live store when a second backend is opened" do
        add_dead_task("1-1-1")
        bytes = dead_tasks_path.binread

        described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)

        expect(dead_tasks_path.binread).to eq(bytes)
      end
    end

    describe "#add_dead_task" do
      it "writes a checksummed newline-delimited entry" do
        exception = raised_exception
        started_at = Time.now.to_i

        returned = add_dead_task("1700000000-99-3", exception)
        finished_at = Time.now.to_i

        expect(returned).to eq("1700000000-99-3")
        expect(dead_tasks_path.binread).to end_with("\n")
        expect(dead_tasks_path.binread.count("\n")).to eq(1)

        entry = stored_entries.first
        expect(entry[:crc]).to eq(entry[:expected_crc])
        expect(entry[:op]).to eq("dead_task")
        expect(entry[:id]).to eq("1700000000-99-3")

        record = stored_records.first
        expect(record[:id]).to eq("1700000000-99-3")
        expect(record[:task_class]).to eq("SendWelcomeEmail")
        expect(record[:attempts]).to eq(3)
        expect(record[:enqueued_at]).to eq(1_700_000_000)
        expect(record[:failed_at]).to be_between(started_at, finished_at)
        expect(record[:exception_class]).to eq("RuntimeError")
        expect(record[:exception_message]).to eq("boom")
        expect(record[:backtrace]).to be_an(Array)
        expect(record[:backtrace]).not_to be_empty
        expect(record[:context]).to eq(Marshal.dump(context))
      end

      it "appends without rewriting existing entries" do
        add_dead_task("1-1-1")
        first = dead_tasks_path.binread
        add_dead_task("2-2-2")

        expect(dead_tasks_path.binread).to start_with(first)
        expect(stored_entries.map { |entry| [entry[:id], entry[:crc] == entry[:expected_crc]] }).to eq(
          [["1-1-1", true], ["2-2-2", true]]
        )
      end

      it "keeps a context containing a newline as a single record" do
        newline_context = ["SendWelcomeEmail", ["line\nbreak"], {}, nil, nil, nil, nil]

        add_dead_task("1-1-1", context: newline_context)

        expect(dead_tasks_path.binread.count("\n")).to eq(1)
        expect(stored_entries.first[:crc]).to eq(stored_entries.first[:expected_crc])
        expect(Marshal.load(stored_records.first[:context])).to eq(newline_context)
      end

      it "caps the stored backtrace" do
        exception = raised_exception
        exception.set_backtrace(Array.new(50) { |i| "frame#{i}" })

        add_dead_task("1-1-1", exception)

        expect(stored_records.first[:backtrace]).to eq(Array.new(20) { |i| "frame#{i}" })
      end

      it "fsyncs the live file after appending" do
        backend
        fsynced = []
        allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |original|
          fsynced << original.receiver.path
          original.call
        end

        add_dead_task("1-1-1")

        expect(fsynced).to eq([dead_tasks_path.to_s])
      end

      it "repairs an incomplete final entry before appending" do
        add_dead_task("1-1-1")
        dead_tasks_path.open("ab") { |storage| storage.write("deadbeef:dead_task:partial") }

        add_dead_task("2-2-2")

        expect(backend.enum_for(:each_dead_task).map { |record| record[:id] }).to eq(["1-1-1", "2-2-2"])
      end

      it "repairs a file containing only an incomplete entry before appending" do
        backend
        dead_tasks_path.open("wb") { |storage| storage.write("deadbeef:dead_task:partial") }

        add_dead_task("1-1-1")

        expect(backend.enum_for(:each_dead_task).map { |record| record[:id] }).to eq(["1-1-1"])
      end

      it "repairs a torn tail longer than one scan chunk" do
        add_dead_task("1-1-1")
        first = dead_tasks_path.binread
        dead_tasks_path.open("ab") { |storage| storage.write("\x01" * 20_000) }

        add_dead_task("2-2-2")

        expect(stored_entries.map { |entry| entry[:id] }).to eq(["1-1-1", "2-2-2"])
        expect(dead_tasks_path.binread).to eq(first + stored_entries.last[:line])
      end

      it "repairs a torn tail that starts exactly one chunk from the end" do
        add_dead_task("1-1-1")
        first = dead_tasks_path.binread
        dead_tasks_path.open("ab") { |storage|
          storage.write("\x01" * described_class::DeadTasksStorage::TAIL_SCAN_CHUNK_SIZE)
        }

        add_dead_task("2-2-2")

        expect(stored_entries.map { |entry| entry[:id] }).to eq(["1-1-1", "2-2-2"])
        expect(dead_tasks_path.binread).to eq(first + stored_entries.last[:line])
      end

      it "truncates a file that is a single oversized incomplete write" do
        backend
        dead_tasks_path.open("wb") { |storage| storage.write("\x01" * 20_000) }

        add_dead_task("1-1-1")

        expect(stored_entries.map { |entry| entry[:id] }).to eq(["1-1-1"])
        expect(dead_tasks_path.binread).to eq(stored_entries.first[:line])
      end

      it "raises when another open file description holds the lock" do
        stub_const("#{described_class}::DeadTasksStorage::LOCK_MAX_ATTEMPTS", 1)
        backend
        holder = File.open(lock_path, File::WRONLY)
        holder.flock(File::LOCK_EX)

        begin
          expect {
            add_dead_task("1-1-1")
          }.to raise_error(Rage::Deferred::DeadTasksLockTimeout, /add a task to/)
          expect(dead_tasks_path.size).to eq(0)

          File.open(lock_path, File::WRONLY) do |third|
            expect(third.flock(File::LOCK_EX | File::LOCK_NB)).to eq(false)
          end

          holder.flock(File::LOCK_UN)
          add_dead_task("1-1-1")
          expect(stored_entries.map { |entry| entry[:id] }).to eq(["1-1-1"])
        ensure
          holder.flock(File::LOCK_UN)
          holder.close
        end
      end

      it "caps lock-retry backoff" do
        intervals = []
        allow(dead_tasks_storage).to receive(:sleep) { |interval| intervals << interval }
        dead_tasks_storage.instance_variable_set(:@locked, true)

        expect { add_dead_task("1-1-1") }.to raise_error(Rage::Deferred::DeadTasksLockTimeout)

        expect(intervals.size).to eq(19)
        expect(intervals).to eq((1..19).map { |attempt| [0.01 * attempt, 0.1].min })
        expect(intervals.max).to eq(described_class::DeadTasksStorage::LOCK_MAX_RETRY_INTERVAL)
      end
    end

    describe "#each_dead_task" do
      def each_dead_task
        backend.enum_for(:each_dead_task).to_a
      end

      def finish_external_traversal(iterator)
        records = []
        while true
          records << iterator.next
        end
      rescue StopIteration
        records
      end

      def append_physical_record(outer_id, record)
        entry = dead_tasks_storage.send(:build_entry, outer_id, record)
        dead_tasks_path.open("ab") { |storage| storage.write(entry) }
      end

      def append_serialized_record(outer_id, serialized_record)
        payload = "dead_task:#{outer_id}:#{serialized_record}"
        crc = Zlib.crc32(payload).to_s(16).rjust(8, "0")
        dead_tasks_path.open("ab") { |storage| storage.write("#{crc}:#{payload}\n") }
      end

      it "keeps backend traversal argument-free" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        add_dead_task("1700000003-1-3")

        expect(backend.method(:each_dead_task).parameters).to eq([[:block, :block]])
        expect { backend.each_dead_task(limit: 1) {} }.to raise_error(ArgumentError)
        expect(each_dead_task.map { |record| record[:id] }).to eq(
          ["1700000001-1-1", "1700000002-1-2", "1700000003-1-3"]
        )
      end

      it "yields the newest frame-valid duplicate" do
        add_dead_task("1700000001-1-1")
        older = stored_records.last
        append_physical_record("1700000001-1-1", older.merge(task_class: "NewTask", failed_at: older[:failed_at] + 1))

        records = each_dead_task

        expect(records.length).to eq(1)
        expect(records.first[:task_class]).to eq("NewTask")
      end

      it "orders a duplicate logical task at its winning record's position" do
        add_dead_task("1700000001-1-1")
        original = stored_records.last
        add_dead_task("1700000002-1-2")
        append_physical_record("1700000001-1-1", original.merge(task_class: "MovedTask"))

        records = each_dead_task

        expect(records.map { |record| record[:id] }).to eq(["1700000002-1-2", "1700000001-1-1"])
        expect(records.last[:task_class]).to eq("MovedTask")
      end

      it "falls back to an older duplicate only when newer frames are physically invalid" do
        add_dead_task("1700000001-1-1")
        dead_tasks_path.open("ab") { |storage| storage.write("deadbeef:dead_task:1700000001-1-1:garbage\n") }

        records = each_dead_task

        expect(records.length).to eq(1)
        expect(records.first[:id]).to eq("1700000001-1-1")
        expect(records.first[:task_class]).to eq("SendWelcomeEmail")
      end

      it "does not fall back when the newest frame-valid payload cannot be decoded" do
        add_dead_task("1700000001-1-1")
        append_serialized_record("1700000001-1-1", "not-a-dumped-string")

        expect { each_dead_task }.to raise_error(RuntimeError, /dumped string/)
      end

      it "silently skips malformed frames and an incomplete tail" do
        add_dead_task("1700000001-1-1")
        dead_tasks_path.open("ab") do |storage|
          storage.write("bad\n")
          storage.write("00000000:not_dead_task:id:payload\n")
          storage.write("deadbeef:dead_task:1700000002-1-2:secret-payload\n")
          storage.write("incomplete-secret-tail")
        end
        snapshot_bytes = dead_tasks_path.binread

        expect {
          expect(each_dead_task.map { |record| record[:id] }).to eq(["1700000001-1-1"])
        }.not_to output.to_stdout
        expect { each_dead_task }.not_to output.to_stderr
        expect(dead_tasks_path.binread).to eq(snapshot_bytes)
      end

      it "does not schema-check frame-valid payloads during selection" do
        add_dead_task("1700000001-1-1")
        valid = stored_records.last
        append_physical_record("1700000001-1-1", valid.merge(id: "inner-id", attempts: "three"))

        expect(each_dead_task).to contain_exactly(include(id: "1700000001-1-1", attempts: "three"))
      end

      it "does not deserialize opaque context bytes" do
        add_dead_task("1700000001-1-1")
        record = stored_records.last.merge(context: "not a Marshal payload")
        append_physical_record("1700000002-1-2", record.merge(id: "1700000002-1-2"))

        expect(each_dead_task.map { |entry| entry[:id] }).to eq(["1700000001-1-1", "1700000002-1-2"])
      end

      it "reads large physical records during the forward scan" do
        add_dead_task("1700000001-1-1")
        record = stored_records.last
        append_physical_record(
          "1700000002-1-2",
          record.merge(id: "1700000002-1-2", exception_message: "x" * 20_000)
        )

        expect(each_dead_task.map { |entry| entry[:id] }).to eq(["1700000001-1-1", "1700000002-1-2"])
      end

      it "returns and decodes only the oldest 20 winning records for first and take" do
        25.times { |index| add_dead_task("170000#{index.to_s.rjust(4, "0")}-1-1") }
        decode_count = 0
        allow(Marshal).to receive(:load).and_wrap_original do |original, *args|
          decode_count += 1
          original.call(*args)
        end

        expected_ids = 20.times.map { |index| "170000#{index.to_s.rjust(4, "0")}-1-1" }

        expect(backend.enum_for(:each_dead_task).first(20).map { |record| record[:id] }).to eq(expected_ids)
        expect(decode_count).to eq(20)

        decode_count = 0
        expect(backend.enum_for(:each_dead_task).take(20).map { |record| record[:id] }).to eq(expected_ids)
        expect(decode_count).to eq(20)
      end

      it "finishes frame-only winner selection before the first yield and decodes only the consumed winner" do
        5.times { |index| add_dead_task("170000000#{index}-1-1") }
        scanned_ids = []
        allow(dead_tasks_storage).to receive(:framed_record).and_wrap_original do |original, entry|
          original.call(entry).tap { |framed_record| scanned_ids << framed_record&.first }
        end
        allow(Marshal).to receive(:load).and_wrap_original do |original, *args|
          expect(scanned_ids).to eq(5.times.map { |index| "170000000#{index}-1-1" })
          original.call(*args)
        end

        first = backend.enum_for(:each_dead_task).first

        expect(first[:id]).to eq("1700000000-1-1")
        expect(Marshal).to have_received(:load).once
      end

      it "decodes each winner immediately before yielding it" do
        3.times { |index| add_dead_task("170000000#{index}-1-1") }
        decoded_ids = []
        yielded_ids = []
        allow(Marshal).to receive(:load).and_wrap_original do |original, *args|
          original.call(*args).tap { |record| decoded_ids << record[:id] }
        end

        backend.each_dead_task do |record|
          yielded_ids << record[:id]
          expect(decoded_ids).to eq(yielded_ids)
        end
      end

      it "does not open or inspect a snapshot until first advancement" do
        add_dead_task("1700000001-1-1")
        allow(dead_tasks_storage).to receive(:with_snapshot).and_call_original
        allow(Marshal).to receive(:load).and_call_original

        iterator = backend.enum_for(:each_dead_task)

        expect(dead_tasks_storage).not_to have_received(:with_snapshot)
        expect(Marshal).not_to have_received(:load)

        iterator.next

        expect(dead_tasks_storage).to have_received(:with_snapshot).once
        expect(Marshal).to have_received(:load).once
      end

      it "excludes an incomplete tail and records appended after first advancement" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        dead_tasks_path.open("ab") { |storage| storage.write("deadbeef:dead_task:partial") }
        iterator = backend.enum_for(:each_dead_task)

        expect(iterator.next[:id]).to eq("1700000001-1-1")
        add_dead_task("1700000003-1-3")

        expect(finish_external_traversal(iterator).map { |record| record[:id] }).to eq(["1700000002-1-2"])
        expect(each_dead_task.map { |record| record[:id] }).to eq(
          ["1700000001-1-1", "1700000002-1-2", "1700000003-1-3"]
        )
      end

      it "keeps the captured inode stable across rename-based compaction" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        add_dead_task("1700000003-1-3")
        iterator = backend.enum_for(:each_dead_task)

        expect(iterator.next[:id]).to eq("1700000001-1-1")
        backend.remove_dead_tasks("1700000002-1-2")

        expect(finish_external_traversal(iterator).map { |record| record[:id] }).to eq(
          ["1700000002-1-2", "1700000003-1-3"]
        )
        expect(each_dead_task.map { |record| record[:id] }).to eq(["1700000001-1-1", "1700000003-1-3"])
      end

      it "releases the permanent lock before decoding and yielding" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        allow(Marshal).to receive(:load).and_wrap_original do |original, *args|
          expect(dead_tasks_storage.instance_variable_get(:@locked)).to eq(false)
          original.call(*args)
        end

        backend.each_dead_task do
          expect(dead_tasks_storage.instance_variable_get(:@locked)).to eq(false)
          File.open(lock_path, File::WRONLY) do |lock|
            expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
            lock.flock(File::LOCK_UN)
          end
        end
      end

      it "closes the snapshot after exhaustion, block exit, and terminal Enumerable exits" do
        add_dead_task("1700000001-1-1")
        descriptors = []
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptors << storage
            operation.call(storage, snapshot_end)
          end
        end
        collection = Rage::Deferred::DeadTasks.new(backend)

        backend.each_dead_task {}
        backend.each_dead_task { break }
        catch(:finished) { backend.each_dead_task { throw :finished } }
        collection.find { true }
        collection.first
        collection.take(1)

        expect(descriptors.length).to eq(6)
        expect(descriptors).to all(be_closed)
      end

      it "keeps a partial external traversal open until it is exhausted" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            operation.call(storage, snapshot_end)
          end
        end
        iterator = backend.enum_for(:each_dead_task)

        iterator.next
        expect(descriptor).not_to be_closed

        finish_external_traversal(iterator)
        expect(descriptor).to be_closed
      end

      it "does not let cleanup replace an active user exception" do
        add_dead_task("1700000001-1-1")
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:close).and_wrap_original do |close|
              close.call
              raise Errno::EIO
            end
            operation.call(storage, snapshot_end)
          end
        end

        expect {
          backend.each_dead_task { raise "user failure" }
        }.to raise_error(RuntimeError, "user failure")
        expect(descriptor).to be_closed
      end

      it "propagates a descriptor cleanup error when it is the only failure" do
        add_dead_task("1700000001-1-1")
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            allow(storage).to receive(:close).and_wrap_original do |close|
              close.call
              raise Errno::EIO
            end
            operation.call(storage, snapshot_end)
          end
        end

        expect {
          backend.each_dead_task {}
        }.to raise_error(Errno::EIO)
      end

      it "propagates a descriptor cleanup error inside an unrelated rescue" do
        add_dead_task("1700000001-1-1")
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            allow(storage).to receive(:close).and_wrap_original do |close|
              close.call
              raise Errno::EIO
            end
            operation.call(storage, snapshot_end)
          end
        end

        begin
          raise "unrelated failure"
        rescue RuntimeError
          expect {
            backend.each_dead_task {}
          }.to raise_error(Errno::EIO)
        end
      end

      it "propagates a lock cleanup error inside an unrelated rescue" do
        lock_file = dead_tasks_storage.instance_variable_get(:@lock_file)
        allow(lock_file).to receive(:flock).and_wrap_original do |flock, operation|
          flock.call(operation).tap do
            raise Errno::EIO if operation == File::LOCK_UN
          end
        end

        begin
          raise "unrelated failure"
        rescue RuntimeError
          expect {
            backend.each_dead_task {}
          }.to raise_error(Errno::EIO)
        end
      end

      it "propagates lazy snapshot-acquisition failures and closes the opened descriptor" do
        descriptor = nil
        allow(dead_tasks_storage).to receive(:complete_record_end) do |storage|
          descriptor = storage
          raise Errno::EACCES
        end
        iterator = backend.enum_for(:each_dead_task)

        expect(descriptor).to be_nil
        expect { iterator.next }.to raise_error(Errno::EACCES)
        expect(descriptor).to be_closed
      end

      it "propagates an open failure from first advancement" do
        backend
        allow(File).to receive(:open).and_call_original
        allow(File).to receive(:open).with(dead_tasks_path, File::RDONLY | File::BINARY).and_raise(Errno::EACCES)
        iterator = backend.enum_for(:each_dead_task)

        expect { iterator.next }.to raise_error(Errno::EACCES)
      end

      it "propagates forward-scan seek failures and closes the snapshot" do
        add_dead_task("1700000001-1-1")
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:seek).and_raise(Errno::EIO)
            operation.call(storage, snapshot_end)
          end
        end

        expect {
          backend.each_dead_task {}
        }.to raise_error(Errno::EIO)
        expect(descriptor).to be_closed
      end

      it "propagates forward-scan read failures and closes the snapshot" do
        add_dead_task("1700000001-1-1")
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:gets).and_raise(Errno::EIO)
            operation.call(storage, snapshot_end)
          end
        end

        expect {
          backend.each_dead_task {}
        }.to raise_error(Errno::EIO)
        expect(descriptor).to be_closed
      end

      it "propagates snapshot lock timeouts on first advancement" do
        stub_const("#{described_class}::DeadTasksStorage::LOCK_MAX_ATTEMPTS", 1)
        dead_tasks_storage.instance_variable_set(:@locked, true)
        iterator = backend.enum_for(:each_dead_task)

        expect { iterator.next }.to raise_error(Rage::Deferred::DeadTasksLockTimeout, /read tasks from/)
      ensure
        dead_tasks_storage.instance_variable_set(:@locked, false)
      end

      it "keeps overlapping and Fiber-interleaved traversals independent" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        first = backend.enum_for(:each_dead_task)
        second = backend.enum_for(:each_dead_task)
        first_fiber = Fiber.new do
          ids = [first.next[:id]]
          Fiber.yield(ids.last)
          ids << first.next[:id]
          first.next
        rescue StopIteration
          ids
        end
        second_fiber = Fiber.new do
          ids = [second.next[:id]]
          Fiber.yield(ids.last)
          ids << second.next[:id]
          second.next
        rescue StopIteration
          ids
        end

        expect(first_fiber.resume).to eq("1700000001-1-1")
        expect(second_fiber.resume).to eq("1700000001-1-1")
        expect(first_fiber.resume).to eq(["1700000001-1-1", "1700000002-1-2"])
        expect(second_fiber.resume).to eq(["1700000001-1-1", "1700000002-1-2"])
      end

      it "keeps a paused traversal usable when another traversal raises" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        paused = backend.enum_for(:each_dead_task)

        expect(paused.next[:id]).to eq("1700000001-1-1")
        expect { backend.each_dead_task { raise "application failure" } }.to raise_error("application failure")
        expect(finish_external_traversal(paused).map { |record| record[:id] }).to eq(["1700000002-1-2"])
      end

      it "establishes separate snapshots on each traversal's first advancement" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        first = backend.enum_for(:each_dead_task)
        second = backend.enum_for(:each_dead_task)

        expect(first.next[:id]).to eq("1700000001-1-1")
        add_dead_task("1700000003-1-3")
        expect(finish_external_traversal(second).map { |record| record[:id] }).to eq(
          ["1700000001-1-1", "1700000002-1-2", "1700000003-1-3"]
        )
        expect(finish_external_traversal(first).map { |record| record[:id] }).to eq(["1700000002-1-2"])
      end

      it "keeps nested traversals independent" do
        add_dead_task("1700000001-1-1")
        add_dead_task("1700000002-1-2")
        outer_ids = []
        nested_ids = nil

        backend.each_dead_task do |record|
          outer_ids << record[:id]
          nested_ids ||= each_dead_task.map { |nested| nested[:id] }
        end

        expect(outer_ids).to eq(["1700000001-1-1", "1700000002-1-2"])
        expect(nested_ids).to eq(outer_ids)
      end
    end

    describe "#find_dead_task" do
      let(:lookup_id) { "1700000001-1-1" }

      def append_lookup_record(outer_id, record)
        entry = dead_tasks_storage.send(:build_entry, outer_id, record)
        dead_tasks_path.open("ab") { |storage| storage.write(entry) }
      end

      def append_lookup_payload(outer_id, serialized_record)
        payload = "dead_task:#{outer_id}:#{serialized_record}"
        crc = Zlib.crc32(payload).to_s(16).rjust(8, "0")
        dead_tasks_path.open("ab") { |storage| storage.write("#{crc}:#{payload}\n") }
      end

      def store_lookup_record(mode)
        add_dead_task(lookup_id)
        original = stored_records.last

        case mode
        when :existing
          original
        when :duplicate
          original.merge(task_class: "NewestTask", failed_at: original[:failed_at] + 1).tap do |record|
            append_lookup_record(lookup_id, record)
          end
        when :frame_invalid_duplicate
          dead_tasks_path.open("ab") { |storage| storage.write("deadbeef:dead_task:#{lookup_id}:secret\n") }
          original
        when :selected_winner_failure
          append_lookup_payload(lookup_id, "not-a-dumped-string")
          [RuntimeError, /dumped string/]
        when :schema_incompatible_duplicate
          original.merge(attempts: "invalid").tap do |record|
            append_lookup_record(lookup_id, record)
          end
        end
      end

      include_examples "a dead-task exact-lookup backend", empty: false

      it "silently skips malformed physical records without disclosing their payload" do
        add_dead_task(lookup_id)
        valid = stored_records.last
        dead_tasks_path.open("ab") { |storage| storage.write("secret without a valid frame\n") }

        expect { expect(backend.find_dead_task(lookup_id)).to eq(valid) }.not_to output.to_stdout
        expect { backend.find_dead_task(lookup_id) }.not_to output.to_stderr
      end

      it "returns a frame-valid schema-incompatible match and excludes an incomplete tail" do
        backend
        record = {
          id: lookup_id, task_class: "Task", attempts: "invalid",
          enqueued_at: 1, failed_at: 2, exception_class: "RuntimeError",
          exception_message: "secret", backtrace: [], context: Marshal.dump(["Task", [], {}])
        }
        append_lookup_record(lookup_id, record)
        dead_tasks_path.open("ab") { |storage| storage.write("incomplete-secret-tail") }
        bytes = dead_tasks_path.binread

        expect(backend.find_dead_task(lookup_id)).to eq(record)
        expect(dead_tasks_path.binread).to eq(bytes)
      end

      it "completes the forward frame scan before decoding the newest match" do
        add_dead_task(lookup_id)
        add_dead_task("1700000002-1-2")
        newest = stored_records.first.merge(exception_message: "newest")
        append_lookup_record(lookup_id, newest)
        add_dead_task("1700000003-1-3")
        scanned_ids = []
        allow(Marshal).to receive(:load).and_call_original
        allow(dead_tasks_storage).to receive(:framed_record).and_wrap_original do |original, entry|
          expect(Marshal).not_to have_received(:load)
          original.call(entry).tap { |framed_record| scanned_ids << framed_record&.first }
        end

        expect(backend.find_dead_task(lookup_id)[:exception_message]).to eq("newest")
        expect(scanned_ids).to eq([lookup_id, "1700000002-1-2", lookup_id, "1700000003-1-3"])
        expect(Marshal).to have_received(:load).once
      end

      it "uses the outer framed id when the decoded payload id differs" do
        add_dead_task(lookup_id)
        append_lookup_record(lookup_id, stored_records.last.merge(id: "different-id"))

        expect(backend.find_dead_task(lookup_id)[:id]).to eq(lookup_id)
      end

      it "finds records with incompatible opaque contexts without loading them" do
        add_dead_task(lookup_id)
        record = stored_records.last.merge(context: "not Marshal")
        append_lookup_record("1700000002-1-2", record.merge(id: "1700000002-1-2"))
        allow(Marshal).to receive(:load).and_call_original

        found = backend.find_dead_task("1700000002-1-2")

        expect(found[:id]).to eq("1700000002-1-2")
        expect(Marshal).to have_received(:load).once
      end

      it "uses an independent snapshot without disturbing a paused enumeration" do
        add_dead_task(lookup_id)
        add_dead_task("1700000002-1-2")
        dead_tasks_path.open("ab") { |storage| storage.write("malformed-secret\n") }
        iterator = backend.enum_for(:each_dead_task)

        expect(iterator.next[:id]).to eq(lookup_id)
        expect(backend.find_dead_task("1700000002-1-2")[:id]).to eq("1700000002-1-2")
        expect(iterator.next[:id]).to eq("1700000002-1-2")
        expect { iterator.next }.to raise_error(StopIteration)
      end

      it "uses the complete-record boundary captured when lookup starts" do
        add_dead_task(lookup_id)
        original = stored_records.last
        appended = false
        newest = original.merge(exception_message: "added during lookup")
        allow(dead_tasks_storage).to receive(:framed_record).and_wrap_original do |method, entry|
          method.call(entry).tap do
            unless appended
              appended = true
              append_lookup_record(lookup_id, newest)
            end
          end
        end

        expect(backend.find_dead_task(lookup_id)).to eq(original)
        expect(backend.find_dead_task(lookup_id)).to eq(newest)
      end

      it "propagates snapshot lock timeouts unchanged" do
        stub_const("#{described_class}::DeadTasksStorage::LOCK_MAX_ATTEMPTS", 1)
        dead_tasks_storage.instance_variable_set(:@locked, true)

        expect {
          backend.find_dead_task(lookup_id)
        }.to raise_error(Rage::Deferred::DeadTasksLockTimeout, /read tasks from/)
      ensure
        dead_tasks_storage.instance_variable_set(:@locked, false)
      end

      it "propagates open failures unchanged" do
        backend
        allow(File).to receive(:open).and_call_original
        allow(File).to receive(:open).with(dead_tasks_path, File::RDONLY | File::BINARY).and_raise(Errno::EACCES)

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EACCES)
      end

      it "propagates forward-scan seek failures and closes the snapshot" do
        add_dead_task(lookup_id)
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:seek).and_raise(Errno::EIO)
            operation.call(storage, snapshot_end)
          end
        end

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EIO)
        expect(descriptor).to be_closed
      end

      it "propagates forward-scan read failures and closes the snapshot" do
        add_dead_task(lookup_id)
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:gets).and_raise(Errno::EIO)
            operation.call(storage, snapshot_end)
          end
        end

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EIO)
        expect(descriptor).to be_closed
      end

      it "does not let cleanup replace an active lookup failure" do
        add_dead_task(lookup_id)
        descriptor = nil
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            descriptor = storage
            allow(descriptor).to receive(:seek).and_raise(Errno::EACCES)
            allow(descriptor).to receive(:close).and_wrap_original do |close|
              close.call
              raise Errno::EIO
            end
            operation.call(storage, snapshot_end)
          end
        end

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EACCES)
        expect(descriptor).to be_closed
      end

      it "propagates a descriptor cleanup error when it is the only failure" do
        add_dead_task(lookup_id)
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            allow(storage).to receive(:close).and_wrap_original do |close|
              close.call
              raise Errno::EIO
            end
            operation.call(storage, snapshot_end)
          end
        end

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EIO)
      end

      it "propagates an operational failure after corruption and a provisional match" do
        backend
        dead_tasks_path.open("ab") { |storage| storage.write("deadbeef:dead_task:#{lookup_id}:secret\n") }
        add_dead_task(lookup_id)
        add_dead_task("1700000002-1-2")
        allow(dead_tasks_storage).to receive(:with_snapshot).and_wrap_original do |original, &operation|
          original.call do |storage, snapshot_end|
            reads = 0
            allow(storage).to receive(:gets).and_wrap_original do |gets|
              reads += 1
              raise Errno::EIO if reads == 3

              gets.call
            end
            operation.call(storage, snapshot_end)
          end
        end

        expect { backend.find_dead_task(lookup_id) }.to raise_error(Errno::EIO)
      end
    end

    describe "#remove_dead_tasks" do
      it "removes the given dead tasks and keeps the others" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")

        expect(backend.remove_dead_tasks("1-1-1")).to eq(1)
        expect(backend.enum_for(:each_dead_task).map { |record| record[:id] }).to eq(["2-2-2"])
        expect(tmp_storage_path).not_to exist
      end

      it "removes several ids given as an array" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")
        add_dead_task("3-3-3")
        surviving = stored_entries[1]

        expect(backend.remove_dead_tasks(["1-1-1", "3-3-3"])).to eq(2)
        expect(dead_tasks_path.binread).to eq(surviving[:line])
        expect(tmp_storage_path).not_to exist
      end

      it "counts duplicate ids in the argument once" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")

        expect(backend.remove_dead_tasks(["1-1-1", "1-1-1"])).to eq(1)
        expect(stored_entries.map { |entry| entry[:id] }).to eq(["2-2-2"])
      end

      it "returns zero for empty input without creating a temp file" do
        add_dead_task("1-1-1")
        bytes = dead_tasks_path.binread

        expect(backend.remove_dead_tasks(nil)).to eq(0)
        expect(backend.remove_dead_tasks([])).to eq(0)
        expect(dead_tasks_path.binread).to eq(bytes)
        expect(tmp_storage_path).not_to exist
      end

      it "leaves an empty live file when every id is removed" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")

        expect(backend.remove_dead_tasks(["1-1-1", "2-2-2"])).to eq(2)
        expect(dead_tasks_path).to exist
        expect(dead_tasks_path.size).to eq(0)
        expect(tmp_storage_path).not_to exist
      end

      it "counts a twice-written id as a single deletion" do
        add_dead_task("1-1-1")
        add_dead_task("1-1-1")

        expect(backend.remove_dead_tasks("1-1-1")).to eq(1)
        expect(dead_tasks_path.size).to eq(0)
      end

      it "drops corrupted and torn lines when a matching id is rewritten out" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")
        surviving = stored_entries[1]
        dead_tasks_path.open("ab") { |storage| storage.write("garbage\npartial") }

        expect(backend.remove_dead_tasks("1-1-1")).to eq(1)
        expect(dead_tasks_path.binread).to eq(surviving[:line])
      end

      it "leaves corrupted residue in place when no ids match" do
        add_dead_task("1-1-1")
        dead_tasks_path.open("ab") { |storage| storage.write("garbage\npartial") }
        bytes = dead_tasks_path.binread

        expect(backend.remove_dead_tasks("absent")).to eq(0)
        expect(dead_tasks_path.binread).to eq(bytes)
        expect(tmp_storage_path).not_to exist
      end

      it "truncates a stale temp file instead of appending to it" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")
        surviving = stored_entries[1]
        tmp_storage_path.open("wb") { |storage| storage.write("stale-tmp-contents\n") }

        expect(backend.remove_dead_tasks("1-1-1")).to eq(1)
        expect(dead_tasks_path.binread).to eq(surviving[:line])
        expect(dead_tasks_path.binread).not_to include("stale-tmp-contents")
        expect(tmp_storage_path).not_to exist
      end

      it "releases the lock when the rewrite raises" do
        add_dead_task("1-1-1")
        File.unlink(dead_tasks_path)

        expect { backend.remove_dead_tasks("1-1-1") }.to raise_error(Errno::ENOENT)

        File.open(lock_path, File::WRONLY) do |lock|
          expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
        end

        File.open(dead_tasks_path, File::WRONLY | File::CREAT | File::BINARY, 0o644) {}
        add_dead_task("2-2-2")
        expect(stored_entries.map { |entry| entry[:id] }).to eq(["2-2-2"])
      end

      context "when the rename fails" do
        it "raises and keeps the store" do
          add_dead_task("1-1-1")
          add_dead_task("2-2-2")
          bytes = dead_tasks_path.binread
          allow(File).to receive(:rename).with(tmp_storage_path, dead_tasks_path).and_raise(Errno::EIO)

          expect { backend.remove_dead_tasks("1-1-1") }.to raise_error(Errno::EIO)
          expect(dead_tasks_path.binread).to eq(bytes)
        end
      end

      context "when the directory sync fails" do
        it "raises after replacing the store" do
          add_dead_task("1-1-1")
          add_dead_task("2-2-2")
          allow(File).to receive(:open).and_call_original
          allow(File).to receive(:open).with(storage_path, File::RDONLY).and_raise(Errno::EIO)

          expect { backend.remove_dead_tasks("1-1-1") }.to raise_error(Errno::EIO)
          expect(stored_entries.map { |entry| entry[:id] }).to eq(["2-2-2"])
        end
      end

      it "fsyncs the storage directory after replacing the live file" do
        add_dead_task("1-1-1")

        expect(File).to receive(:rename).with(tmp_storage_path, dead_tasks_path).ordered.and_call_original
        expect(dead_tasks_storage).to receive(:sync_storage_directory).ordered.and_call_original

        backend.remove_dead_tasks("1-1-1")
      end

      it "fsyncs the temp file and directory only when a record is removed" do
        add_dead_task("1-1-1")
        add_dead_task("2-2-2")
        fsynced = []
        allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |original|
          fsynced << original.receiver.path
          original.call
        end

        backend.remove_dead_tasks("1-1-1")
        expect(fsynced).to eq([tmp_storage_path.to_s, storage_path.to_s])

        fsynced.clear
        backend.remove_dead_tasks("absent")
        expect(fsynced).to eq([])
      end

      it "leaves the queue untouched when no ids match" do
        add_dead_task("1-1-1")

        expect(backend.remove_dead_tasks("nope")).to eq(0)
        expect(backend.enum_for(:each_dead_task).map { |record| record[:id] }).to eq(["1-1-1"])
        expect(tmp_storage_path).not_to exist
      end

      it "raises instead of reporting zero when the store is already locked" do
        stub_const("#{described_class}::DeadTasksStorage::LOCK_MAX_ATTEMPTS", 1)
        dead_tasks_storage.instance_variable_set(:@locked, true)

        expect {
          backend.remove_dead_tasks("1-1-1")
        }.to raise_error(Rage::Deferred::DeadTasksLockTimeout, /delete tasks from/)
      end
    end

    it "shares one store across two backend instances" do
      other = described_class.new(path: storage_path, prefix: prefix, fsync_frequency: fsync_frequency, adopt_orphaned_tasks:)

      add_dead_task("1-1-1")
      other.add_dead_task("2-2-2", context, exception, task_class: "SendWelcomeEmail", attempts: 3)
      add_dead_task("3-3-3")

      expect(stored_entries.map { |entry| [entry[:id], entry[:crc] == entry[:expected_crc]] }).to eq(
        [["1-1-1", true], ["2-2-2", true], ["3-3-3", true]]
      )
      expect(storage_path.glob("#{prefix}dead_tasks-0")).to eq([dead_tasks_path])
      expect(storage_path.glob("#{prefix}dead_tasks.lock")).to eq([lock_path])
    end
  end
end
