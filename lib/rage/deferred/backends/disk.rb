# frozen_string_literal: true

require "zlib"

##
# `Rage::Deferred::Backends` implements a storage layer to persist deferred tasks.
# A storage should implement the following instance methods:
#
# * `add_task` - called when a task has to be added to the storage;
# * `remove_task` - called when a task has to be removed from the storage;
# * `start` - called once when a worker starts; yields the tasks this worker has to run, as a list of
#   `[task_id, context, publish_at]`, in one or more batches, at once or later;
# * `add_dead_task` - called when a task has exhausted its retries or aborted them;
# * `each_dead_task` - yields one record for each task ID that exists when traversal starts;
#   if multiple records have the same task ID, it yields the newest record;
#   records added during traversal are not included;
# * `find_dead_task` - returns the newest dead-task record with the exact task ID;
# * `remove_dead_tasks` - takes one task ID String or an Array of them, permanently deletes every record
#   with those IDs, and returns the number of distinct IDs removed;
# * `flush_tasks` - optional; makes the `add_task` writes made so far durable at once;
#
# @private
class Rage::Deferred::Backends::Disk
  def initialize(path:, prefix:, fsync_frequency:, adopt_orphaned_tasks:)
    @tasks_storage = TasksStorage.new(path:, prefix:, fsync_frequency:)
    @orphan_scanner = OrphanScanner.new(@tasks_storage, path:, prefix:) if adopt_orphaned_tasks
    @dead_tasks_storage = DeadTasksStorage.new(path:, prefix:)
  end

  # Add a record to the log representing a new task.
  # @param task [Rage::Deferred::Task]
  # @param publish_at [Integer, nil]
  # @param task_id [String, nil]
  # @return [String]
  def add_task(task, publish_at: nil, task_id: nil)
    @tasks_storage.add(task, publish_at:, task_id:)
  end

  # Add a record to the log representing a task removal.
  # @param task_id [String]
  def remove_task(task_id)
    @tasks_storage.remove(task_id)
  end

  # Synchronize pending writes to disk immediately, without waiting for the periodic sync timer.
  def flush_tasks
    @tasks_storage.sync!
  end

  # Yield the tasks left in the storage. If adoption is on, then keep looking for the tasks that processes
  # without a running server leave behind. Those tasks are yielded later, from a scheduled fiber.
  # @yieldparam tasks [Array<(String, Array, Integer, nil)>] task ID, context, publish_at
  # @return [void]
  def start(&block)
    # boot recovery comes before the first scan
    block.call(pending_tasks)
    @orphan_scanner&.start(&block)
  end

  # Return a list of pending tasks in the storage.
  # @return [Array<(String, Rage::Deferred::Task, Integer, Integer)>
  def pending_tasks
    @tasks_storage.pending_tasks
  end

  # Add a task to the dead-tasks store.
  # @param task_id [String] the id the task was persisted with
  # @param context [Array] the serializable execution context of the task
  # @param exception [Exception] the exception raised during the last attempt
  # @param task_class [Class, String] the class of the task
  # @param attempts [Integer] the number of attempts made to process the task
  # @return [String] the id of the dead-task record
  # @raise [Rage::Deferred::DeadTasksLockTimeout] if the dead-tasks store cannot be locked
  def add_dead_task(task_id, context, exception, task_class:, attempts:)
    @dead_tasks_storage.add(task_id, context, exception, task_class:, attempts:)
  end

  # Yield one record for each task ID that exists when traversal starts.
  # If multiple records have the same task ID, yield the newest record.
  # Do not include records that Rage adds during traversal.
  # Yield records from oldest to newest.
  # @yieldparam record [Hash] a dead-task record
  # @return [Rage::Deferred::Backends::Disk::DeadTasksStorage]
  def each_dead_task(&block)
    @dead_tasks_storage.each(&block)
  end

  # Return the newest dead-task record with the exact task ID.
  # @param id [String] the task ID
  # @return [Hash, nil] the matching record, or nil if there is no matching record
  def find_dead_task(id)
    @dead_tasks_storage.find_by_id(id)
  end

  # Permanently delete dead-lettered tasks.
  # @param ids [String, Array<String>] the ids of the dead-task records
  # @return [Integer] the number of distinct ids removed; several records with one id count once
  # @raise [Rage::Deferred::DeadTasksLockTimeout] if the dead-tasks store cannot be locked
  def remove_dead_tasks(ids)
    @dead_tasks_storage.remove(ids)
  end

  ##
  # Finds and removes an unfinished record at the end of a storage file.
  #
  # @private
  module TornTail
    TAIL_SCAN_CHUNK_SIZE = 8_192

    private

    # Return the byte position after the last complete record.
    # A complete record ends with a newline.
    # If the file has an incomplete tail, scan backwards in fixed-size chunks.
    # Do not parse a record during this scan.
    # Do not change the file.
    # Return zero if the file has no complete record.
    # @param storage [File] an open WAL or dead-task file
    # @return [Integer] the byte boundary after the last complete record
    def complete_record_end(storage)
      storage.seek(0, IO::SEEK_END)
      end_position = storage.pos
      return 0 if end_position == 0

      storage.seek(-1, IO::SEEK_END)
      return end_position if storage.read(1) == "\n"

      position = end_position
      while position > 0
        chunk_start = [position - TAIL_SCAN_CHUNK_SIZE, 0].max
        storage.seek(chunk_start, IO::SEEK_SET)
        chunk = storage.read(position - chunk_start)

        if (newline_index = chunk.rindex("\n"))
          return chunk_start + newline_index + 1
        end

        position = chunk_start
      end

      0
    end

    # Remove bytes after the last complete record. An interrupted append can leave these bytes.
    # @param storage [File] an open WAL or dead-task file, opened for reading and writing
    # @return [void]
    def repair_torn_tail(storage)
      truncate_at = complete_record_end(storage)
      storage.truncate(truncate_at) if truncate_at < storage.size
    end
  end

  ##
  # The write-ahead log holding tasks that are yet to be processed. Every worker owns its own
  # storage file and never reads the files owned by the other workers, except during recovery.
  #
  # @private
  class TasksStorage
    include TornTail

    STORAGE_VERSION = "0"
    STORAGE_SIZE_INCREASE_RATIO = 1.5

    DEFAULT_PUBLISH_AT = "0"
    DEFAULT_STORAGE_SIZE_LIMIT = 2_000_000

    ADOPTION_BATCH_SIZE = 100

    def initialize(path:, prefix:, fsync_frequency:)
      @storage_path = path
      @storage_prefix = "#{prefix}#{STORAGE_VERSION}"
      @fsync_frequency = fsync_frequency

      @storage_path.mkpath

      # try to open and take ownership of all storage files in the storage directory
      storage_files = @storage_path.glob("#{@storage_prefix}-*").filter_map do |file_path|
        file = file_path.open("a+b")
        if file.flock(File::LOCK_EX | File::LOCK_NB)
          repair_torn_tail(file)
          sleep 0.01 # reduce contention between workers
          file
        else
          file.close
        end
      end

      # if there are no storage files - create one;
      # otherwise the first one is used as the main storage; the rest will be merged into the main storage
      if storage_files.empty?
        @storage = create_storage
      else
        @storage = storage_files[0]
        @recovered_storages = storage_files[1..] if storage_files.length > 1
      end

      # include recovered storages from crashed/previous workers
      all_storages = [@storage, *@recovered_storages].compact

      # find the highest task timestamp across all storage files
      storage_file_max_timestamp = all_storages.map do |storage|
        max_timestamp = 0
        storage.tap(&:rewind).each_line(chomp: true) do |entry|
          next unless entry[9...12] == "add"
          timestamp = entry[13..].split("-").first.to_i
          max_timestamp = timestamp if timestamp > max_timestamp
        end
        max_timestamp
      end.max.to_i

      # apply Lamport IR2(b) From time, clocks and the ordering of
      # events in a distributed system to guard against clock skew
      task_id_seed = [Time.now.to_i, storage_file_max_timestamp].max + 1

      @task_id_base, @task_id_i = "#{task_id_seed}-#{Process.pid}", 0
      Iodine.run_every(1_000) do
        task_id_seed += 1
        @task_id_base, @task_id_i = "#{task_id_seed}-#{Process.pid}", 0
      end

      @storage_size_limit = DEFAULT_STORAGE_SIZE_LIMIT
      @storage_size = @storage.size
      @fsync_scheduled = false
      @should_rotate = false

      # we use different counters for different tasks:
      # delayed tasks are stored in the hash; for regular tasks we only maintain a counter;
      # this information is only used during storage rotation
      @immediate_tasks_in_queue = 0
      @delayed_tasks = {}

      # a rotation does not start while `merge` copies an orphan WAL into the main WAL
      @merging = false

      # ensure data is written to disk
      @storage_has_changes = false
      Iodine.run_every(@fsync_frequency) do
        if @storage_has_changes
          @storage_has_changes = false
          @storage.fsync
        end
      end
    end

    # Add a record to the log representing a new task.
    # @param task [Rage::Deferred::Task]
    # @param publish_at [Integer, nil]
    # @param task_id [String, nil]
    # @return [String]
    def add(task, publish_at: nil, task_id: nil)
      serialized_task = Marshal.dump(task).dump

      persisted_task_id = task_id || generate_task_id

      entry = build_add_entry(persisted_task_id, serialized_task, publish_at)
      write_to_storage(entry)

      if publish_at
        @delayed_tasks[persisted_task_id] = [serialized_task, publish_at]
      else
        @immediate_tasks_in_queue += 1
      end

      persisted_task_id
    end

    # Add a record to the log representing a task removal.
    # @param task_id [String]
    def remove(task_id)
      write_to_storage(build_remove_entry(task_id))

      if @delayed_tasks.has_key?(task_id)
        @delayed_tasks.delete(task_id)
      else
        @immediate_tasks_in_queue -= 1
      end

      # rotate the storage once the size is over the limit and all non-delayed tasks are processed;
      # a merge holds the rotation back, because the rotation would delete the copied records with the old WAL
      rotate_storage if @should_rotate && @immediate_tasks_in_queue == 0 && !@merging
    end

    # Return a list of pending tasks in the storage.
    # @return [Array<(String, Rage::Deferred::Task, Integer, Integer)>
    def pending_tasks
      if @recovered_storages
        # `@recovered_storages` will only be present if the server has previously crashed and left
        # some storage files behind, or if the new cluster is started with fewer workers than before;
        # TLDR: this code is expected to execute very rarely
        @recovered_storages.each { |storage| recover_tasks(storage.tap(&:rewind)) }
      end

      # find pending tasks in the storage;
      # don't pause between the lines: boot runs on the root fiber, where `Fiber.pause` raises
      tasks, corrupted_tasks_count = wal_entries(@storage.tap(&:rewind))

      if corrupted_tasks_count != 0
        puts "WARNING: Detected #{corrupted_tasks_count} corrupted deferred task(s)"
      end

      tasks.filter_map do |task_id, entry|
        loaded_task = load_entry(task_id, entry)
        next unless loaded_task

        _, task, publish_at, serialized_task = loaded_task

        if publish_at
          @delayed_tasks[task_id] = [serialized_task, publish_at]
        else
          @immediate_tasks_in_queue += 1
        end

        [task_id, task, publish_at]
      end
    end

    # @return [String] the path of the main WAL
    # @private
    def path
      @storage.path
    end

    # Copy the pending tasks of a locked orphan WAL into the main WAL, make the copy durable,
    # delete the orphan WAL, and count its tasks.
    # A raise before the delete leaves the counts unchanged.
    # A rotation does not start meanwhile, because it would delete the copied records with the old WAL.
    # @param file [File] the orphan WAL, locked by this process
    # @return [Array<(String, Object, Integer, nil)>] task ID, task, publish_at
    # @private
    def merge(file)
      @merging = true

      repair_torn_tail(file)

      entries, corrupted_count = wal_entries(file.tap(&:rewind)) do |line_number|
        # let the worker serve requests while it parses a large WAL
        Fiber.pause if (line_number % ADOPTION_BATCH_SIZE) == 0
      end

      if corrupted_count != 0
        puts "WARNING: Detected #{corrupted_count} corrupted deferred task(s)"
      end

      loaded_tasks = []

      entries.each_slice(ADOPTION_BATCH_SIZE) do |batch|
        lines = batch.filter_map do |task_id, entry|
          loaded_task = load_entry(task_id, entry)
          next unless loaded_task

          loaded_tasks << loaded_task
          "#{entry}\n"
        end

        # inside `Fiber.blocking`, `write` and `flush` are direct system calls that raise on error;
        # the size limit stays as it is, so the WAL rotates as usual
        Fiber.blocking do
          write_to_storage(lines.join)
          @storage.flush
        end

        Fiber.pause
      end

      Fiber.blocking { sync! }

      # unlink first, so that no process can lock the file while it still has a name
      File.unlink(file.path)
      file.close

      loaded_tasks.map do |task_id, task, publish_at, serialized_task|
        if publish_at
          @delayed_tasks[task_id] = [serialized_task, publish_at]
        else
          @immediate_tasks_in_queue += 1
        end

        [task_id, task, publish_at]
      end
    ensure
      @merging = false
    end

    # Synchronize the active WAL, then its directory.
    # Keep the timer dirty state unchanged.
    # @private
    def sync!
      @storage.fsync
      sync_storage_directory
    end

    private

    # Parse a WAL and keep the newest `add` entry of each task that was not removed.
    # @param storage [File] the WAL, positioned at its start
    # @yield [line_number] optional; called before each line is parsed
    # @yieldparam line_number [Integer] the number of the line, starting from 1
    # @return [Array<(Hash{String => String}, Integer)>] the entries by task ID and the number of corrupted entries
    def wal_entries(storage)
      entries = {}
      corrupted_count = 0

      storage.each_line(chomp: true).with_index(1) do |entry, line_number|
        yield line_number if block_given?

        signature, op, payload = entry[0...8], entry[9...12], entry[9..]
        next if signature&.empty? || payload&.empty? || op&.empty?

        unless signature == Zlib.crc32(payload).to_s(16).rjust(8, "0")
          corrupted_count += 1
          next
        end

        if op == "add"
          task_id = entry[13...entry.index(":", 13).to_i]
          entries[task_id] = entry
        elsif op == "rem"
          task_id = entry[13..]
          entries.delete(task_id)
        end
      end

      [entries, corrupted_count]
    end

    # Load the task of an `add` entry.
    # Log a task that fails to load, and return `nil` for it.
    # @param task_id [String]
    # @param entry [String] the `add` entry without its newline
    # @return [Array<(String, Object, Integer, String)>, nil] task ID, task, publish_at, serialized task
    def load_entry(task_id, entry)
      _, _, _, serialized_publish_at, serialized_task = entry.split(":", 5)

      task = Marshal.load(serialized_task.undump)
      publish_at = (serialized_publish_at == DEFAULT_PUBLISH_AT ? nil : serialized_publish_at.to_i)

      [task_id, task, publish_at, serialized_task]
    rescue ArgumentError, NameError, TypeError => e
      puts "ERROR: Can't deserialize the task with id #{task_id}: (#{e.class}) #{e.message}"
      nil
    end

    # Call `fsync` on the storage directory, so that the directory entry of a new WAL file is durable.
    # @return [void]
    def sync_storage_directory
      File.open(@storage_path, File::RDONLY) { |directory| directory.fsync }
    end

    def generate_task_id
      @task_id_i += 1
      "#{@task_id_base}-#{@task_id_i}"
    end

    def create_storage
      file = @storage_path.join("#{@storage_prefix}-#{Time.now.strftime("%Y%m%d")}-#{Process.pid}-#{rand(0x100000000).to_s(36)}")

      storage = file.open("a+b").tap { |f| f.flock(File::LOCK_EX) }
      sync_storage_directory

      storage
    end

    def write_to_storage(content, adjust_size_limit: false)
      @storage.write(content)
      @storage_has_changes = true

      @storage_size += content.bytesize
      @should_rotate = true if @storage_size >= @storage_size_limit

      if adjust_size_limit
        # if the data copied from recovered storages or during the rotation takes up most of the storage, we might
        # end up in an infinite rotation loop; instead, we dynamically increase the storage size limit
        if @storage_size * STORAGE_SIZE_INCREASE_RATIO >= @storage_size_limit
          @storage_size_limit *= STORAGE_SIZE_INCREASE_RATIO
          @should_rotate = false
        end
      end
    end

    def rotate_storage
      old_storage = @storage
      @storage = nil # in case `create_storage` ends up blocking the fiber

      # create a new storage and update internal state;
      # after this point all new tasks will be written to the new storage
      @should_rotate = false
      @storage_size = 0
      @storage_size_limit = DEFAULT_STORAGE_SIZE_LIMIT
      @storage = create_storage

      # copy delayed tasks to the new storage in batches
      @delayed_tasks.keys.each_slice(100) do |task_ids|
        entries = task_ids.filter_map do |task_id|
          # don't copy the task if it has already been processed during the rotation
          next unless @delayed_tasks.has_key?(task_id)

          serialized_task, publish_at = @delayed_tasks[task_id]
          build_add_entry(task_id, serialized_task, publish_at)
        end

        write_to_storage(entries.join, adjust_size_limit: true)

        Fiber.pause
      end

      # delete the old storage ensuring the copied data has already been written to disk
      Iodine.run_after(@fsync_frequency) do
        cleanup_storage(old_storage)
      end
    end

    def build_add_entry(task_id, serialized_task, publish_at)
      entry = "add:#{task_id}:#{publish_at || DEFAULT_PUBLISH_AT}:#{serialized_task}"
      crc = Zlib.crc32(entry).to_s(16).rjust(8, "0")

      "#{crc}:#{entry}\n"
    end

    def build_remove_entry(task_id)
      entry = "rem:#{task_id}"
      crc = Zlib.crc32(entry).to_s(16).rjust(8, "0")

      "#{crc}:#{entry}\n"
    end

    def recover_tasks(storage)
      # copy records to the main storage
      while (content = storage.read(262_144))
        write_to_storage(content, adjust_size_limit: true)
      end

      Iodine.run_after(@fsync_frequency) do
        cleanup_storage(storage)
      end
    end

    def cleanup_storage(storage)
      path = storage.path
      storage.close
      File.unlink(path) if File.exist?(path)
    end
  end

  ##
  # Finds the WALs that no process holds and has the tasks storage merge them. A WAL whose adoption
  # failed stays locked, and the scanner tries it again after a pause that grows with each failure.
  #
  # @private
  class OrphanScanner
    SCAN_INTERVAL = 30_000 # ms
    RETRY_PAUSE = 60 # seconds
    MAX_RETRY_PAUSE = 300 # seconds

    # @param tasks_storage [TasksStorage] the storage that merges the WALs
    # @param path [Pathname] the storage directory
    # @param prefix [String] the prefix of the storage files
    def initialize(tasks_storage, path:, prefix:)
      @tasks_storage = tasks_storage
      @storage_path = path
      @storage_prefix = "#{prefix}#{TasksStorage::STORAGE_VERSION}"

      # a scan that starts while an adoption runs does nothing
      @running = false
      # a path maps to `{ file:, failures:, retry_at: }`, where `file` is `nil` if the open or lock raised
      @failed_sources = {}
    end

    # Scan on a timer, in one worker per server.
    # @yieldparam tasks [Array<(String, Array, Integer, nil)>] task ID, context, publish_at
    # @return [void]
    def start(&block)
      Rage::Internal.pick_a_worker(purpose: "deferred-adoption") do
        Iodine.run_every(SCAN_INTERVAL) do
          next if Iodine.stopping? || @running

          files = take_files
          adopt_files(files, &block) unless files.empty?
        rescue => e
          # the scan runs in a timer callback, where an error that nothing rescues reaches only Iodine's log
          puts "ERROR: Failed to scan for orphan deferred tasks: #{e.class} (#{e.message})"
        end
      end
    end

    private

    # Return the due failed sources and the new orphan WALs this process could lock.
    # Run on the caller's fiber, with no yield.
    # @return [Array<File>] the taken files, locked by this process
    def take_files
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      taken_files = []
      candidates = {} # path => failures so far

      @failed_sources.each do |path, source|
        next if source[:retry_at] > now

        if source[:file]
          taken_files << source[:file]
        else
          candidates[path] = source[:failures]
          @failed_sources.delete(path)
        end
      end

      main_storage_path = @tasks_storage.path
      @storage_path.glob("#{@storage_prefix}-*").each do |path|
        path = path.to_s
        next if path == main_storage_path || @failed_sources.has_key?(path) || candidates.has_key?(path)
        candidates[path] = 0
      end

      candidates.each do |path, failures|
        file = take_file(path, failures)
        taken_files << file if file
      end

      taken_files
    end

    # Merge the taken files into the main WAL in a scheduled fiber, then call the block once with their tasks.
    # A file that raises stays locked as a failed source. Stop at shutdown.
    # @param files [Array<File>] the taken files
    # @yieldparam tasks [Array<(String, Array, Integer, nil)>] task ID, context, publish_at
    # @return [void]
    def adopt_files(files, &block)
      @running = true

      Fiber.schedule do
        adopted_tasks = []

        files.each do |file|
          break if Iodine.stopping?

          path = file.path

          begin
            adopted_tasks.concat(@tasks_storage.merge(file))
            @failed_sources.delete(path)
          rescue => e
            puts "ERROR: Failed to adopt deferred tasks from #{path}: (#{e.class}) #{e.message}"
            record_failed_source(path, file, (@failed_sources.dig(path, :failures) || 0) + 1)
          end
        end

        block.call(adopted_tasks) unless adopted_tasks.empty?
      rescue => e
        puts "ERROR: Failed to adopt deferred tasks: (#{e.class}) #{e.message}"
      ensure
        @running = false
      end
    end

    # Open and lock an orphan WAL without waiting.
    # Return `nil` for a file that is gone or that another process holds.
    # @param path [String]
    # @param failures [Integer] the failed attempts on this path so far
    # @return [File, nil]
    def take_file(path, failures)
      # `r+b` fails on a missing file instead of creating an empty one
      file = File.open(path, "r+b")

      # `nlink` is zero if the owner deleted the file after the open
      unless file.flock(File::LOCK_EX | File::LOCK_NB) && !file.stat.nlink.zero?
        file.close
        return
      end

      file
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      file&.close
      puts "ERROR: Failed to open deferred task storage #{path}: (#{e.class}) #{e.message}"
      record_failed_source(path, nil, failures + 1)
      nil
    end

    # Remember a source whose adoption failed, and when to try it again.
    # @param path [String]
    # @param file [File, nil] the locked file, or `nil` if the open or lock raised
    # @param failures [Integer] the failed attempts on this path, the current one included
    def record_failed_source(path, file, failures)
      retry_pause = [RETRY_PAUSE * 2**(failures - 1), MAX_RETRY_PAUSE].min
      retry_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + retry_pause

      @failed_sources[path] = { file:, failures:, retry_at: }
    end
  end

  ##
  # Stores tasks that exhausted or aborted their retries so they can be inspected or replayed.
  #
  # All workers and processes share one append-only file. An exclusive, non-blocking file lock
  # serializes access; lock acquisition is retried briefly before an operation fails. Deletions
  # replace the file atomically, so a crash cannot leave a partially rewritten store.
  #
  # @private
  class DeadTasksStorage
    include TornTail

    STORAGE_VERSION = "0"

    LOCK_MAX_ATTEMPTS = 20
    LOCK_RETRY_INTERVAL = 0.01
    LOCK_MAX_RETRY_INTERVAL = 0.1

    BACKTRACE_LIMIT = 20

    ENTRY_OP = "dead_task"
    ENTRY_CRC_HEX_WIDTH = 8

    # Open or create the shared dead-tasks store and its stable lock file.
    # @param path [Pathname] directory in which storage files are kept
    # @param prefix [String] prefix used for storage file names
    def initialize(path:, prefix:)
      path.mkpath

      @storage_path = path.join("#{prefix}dead_tasks-#{STORAGE_VERSION}")
      @tmp_storage_path = Pathname("#{@storage_path}.tmp")
      @lock_file = File.open(path.join("#{prefix}dead_tasks.lock"), File::WRONLY | File::CREAT, 0o644)
      @locked = false

      File.open(@storage_path, File::WRONLY | File::CREAT | File::BINARY, 0o644) {}
      sync_storage_directory
    end

    # Persist a failed task and its final error details.
    # @param task_id [String] id assigned when the task was enqueued
    # @param context [Object] serializable context needed to replay the task
    # @param exception [Exception] error raised by the final attempt
    # @param task_class [Class, String] task class or its name
    # @param attempts [Integer] number of processing attempts made
    # @return [String] the persisted task id
    # @raise [Rage::Deferred::DeadTasksLockTimeout] if the store cannot be locked
    def add(task_id, context, exception, task_class:, attempts:)
      record = {
        id: task_id,
        task_class: task_class.to_s,
        attempts: attempts.to_i,
        # the timestamp the task was originally enqueued at is a part of its id
        enqueued_at: task_id.to_s.split("-").first.to_i,
        failed_at: Time.now.to_i,
        exception_class: exception.class.name,
        exception_message: exception.message.to_s,
        backtrace: exception.backtrace&.first(BACKTRACE_LIMIT) || [],
        # the context is stored as an opaque blob so that reading the record never depends
        # on the task class being loadable in the process that reads it
        context: Marshal.dump(context)
      }

      entry = build_entry(task_id, record)

      with_lock("add a task to") do
        File.open(@storage_path, File::RDWR | File::APPEND | File::BINARY) do |storage|
          repair_torn_tail(storage)
          storage.write(entry)
          storage.fsync
        end

        task_id
      end
    end

    # Yield each selected dead-task record from oldest to newest.
    #
    # The method locks the store and opens the current file.
    # It sets a read boundary after the last complete record.
    # It then releases the lock.
    # A record that Rage adds after this step is not part of the traversal.
    #
    # The method scans each complete record before it yields the first record.
    # For each task ID, it selects the newest record that has a valid frame.
    #
    # The method decodes one selected record immediately before it yields that record.
    # It does not decode the next record while the caller processes the current record.
    # Each call uses independent traversal state.
    #
    # @yieldparam record [Hash] a decoded dead-task record
    # @return [self]
    # @raise [Rage::Deferred::DeadTasksLockTimeout] if the store cannot be locked
    # @raise [SystemCallError] when an operation on the selected storage file fails
    def each
      with_snapshot do |storage, snapshot_end|
        records_index(storage, snapshot_end).each do |task_id, (offset, length)|
          storage.seek(offset, IO::SEEK_SET)

          begin
            record = Marshal.load(storage.read(length).undump)
          rescue ArgumentError, NameError, TypeError => e
            puts "ERROR: Can't deserialize the dead-lettered task with id #{task_id}: (#{e.class}) #{e.message}"
            next
          end

          # yield outside the `rescue`, so that an error raised by the caller's block is not swallowed
          yield record.merge(id: task_id)
        end

        self
      end
    end

    # Return the newest record with the exact task ID.
    #
    # Scan all complete records in the fixed snapshot.
    # Do not decode a candidate record during the scan.
    # After the scan, decode only the newest matching record.
    # @param id [String] the persisted task ID
    # @return [Hash, nil] the decoded record, or nil if there is no matching record
    # @raise [Rage::Deferred::DeadTasksLockTimeout] if the store cannot be locked
    # @raise [SystemCallError] when an operation on the selected storage file fails
    def find_by_id(id)
      with_snapshot do |storage, snapshot_end|
        serialized_record_location = nil
        each_framed_record(storage, snapshot_end) do |task_id, offset, length|
          next unless task_id == id

          serialized_record_location = [offset, length]
        end

        next unless serialized_record_location

        offset, length = serialized_record_location
        storage.seek(offset, IO::SEEK_SET)

        begin
          record = Marshal.load(storage.read(length).undump)
        rescue ArgumentError, NameError, TypeError => e
          puts "ERROR: Can't deserialize the dead-lettered task with id #{id}: (#{e.class}) #{e.message}"
          next
        end

        record.merge(id: id)
      end
    end

    # Permanently delete the records with the given ids.
    # @param ids [String, Array<String>] one or more persisted task ids
    # @return [Integer] the number of distinct ids removed; several records with one id count once
    # @raise [Rage::Deferred::DeadTasksLockTimeout] if the store cannot be locked
    def remove(ids)
      ids = Array(ids)
      return 0 if ids.empty?

      index = {}
      ids.each { |id| index[id] = true }

      with_lock("delete tasks from") do
        removed_ids = {}

        File.open(@tmp_storage_path, File::WRONLY | File::CREAT | File::TRUNC | File::BINARY, 0o644) do |tmp|
          File.open(@storage_path, File::RDONLY | File::BINARY) do |storage|
            storage.each_line do |entry|
              id, = framed_record(entry.chomp)

              if id.nil?
                next # drop corrupted records; they can neither be listed nor deleted otherwise
              elsif index[id]
                removed_ids[id] = true
              else
                tmp.write(entry)
              end
            end
          end

          tmp.fsync unless removed_ids.empty?
        end

        removed_count = removed_ids.length

        if removed_count > 0
          File.rename(@tmp_storage_path, @storage_path)
          sync_storage_directory
        else
          File.unlink(@tmp_storage_path)
        end

        removed_count
      end
    end

    private

    # Index the newest valid payload location for each task ID.
    # If the index contains the duplicate task ID, the method removes the ID before it adds the newer record.
    # This operation moves the ID to the position of its newest record.
    # Hash insertion order then gives the required order from oldest to newest.
    # @param storage [File] the descriptor for the fixed snapshot
    # @param snapshot_end [Integer] the byte boundary after its last complete record
    # @return [Hash{String => Array<(Integer, Integer)>}] ordered serialized-payload locations
    def records_index(storage, snapshot_end)
      records_index = {}
      each_framed_record(storage, snapshot_end) do |task_id, offset, length|
        records_index.delete(task_id)
        records_index[task_id] = [offset, length].freeze
      end

      records_index
    end

    # Scan each complete record up to the fixed snapshot boundary.
    # Silently skip a malformed frame or an invalid CRC.
    # Do not decode or inspect a serialized payload.
    # @param storage [File] the descriptor for the fixed snapshot
    # @param snapshot_end [Integer] the byte boundary after its last complete record
    # @yieldparam task_id [String] the task ID from the storage frame
    # @yieldparam offset [Integer] the serialized payload's byte offset
    # @yieldparam length [Integer] the serialized payload's byte length
    # @return [void]
    # @private
    def each_framed_record(storage, snapshot_end)
      position = 0
      storage.seek(0, IO::SEEK_SET)

      while position < snapshot_end
        offset = position
        entry = storage.gets
        break unless entry

        position += entry.bytesize
        length = entry.bytesize - 1
        entry = entry.byteslice(0, length)
        task_id, serialized_record = framed_record(entry)
        next unless task_id

        serialized_record_offset = offset + length - serialized_record.bytesize
        yield task_id, serialized_record_offset, serialized_record.bytesize
      end
    end

    # Lock the store, open the live file, and find the last complete record.
    # Release the lock before the block scans, decodes, or yields a record.
    # Keep the file descriptor open while the block runs.
    # The descriptor continues to identify the same file if another operation replaces the live path.
    # Close the descriptor when the block exits.
    # If the block and `File#close` both raise exceptions, the method re-raises the block's exception.
    # @yieldparam storage [File] the descriptor for the fixed snapshot
    # @yieldparam snapshot_end [Integer] the fixed end position of the last complete record
    # @yieldreturn [Object] the result from the read operation
    # @return [Object] the block result
    def with_snapshot
      storage = nil
      active_exception = nil

      begin
        snapshot_end = with_lock("read tasks from") do
          storage = File.open(@storage_path, File::RDONLY | File::BINARY)
          complete_record_end(storage)
        end

        yield storage, snapshot_end
      rescue Exception => e
        active_exception = e
        raise
      ensure
        begin
          storage.close if storage && !storage.closed?
        rescue
          raise unless active_exception
        end
      end
    end

    # Validate the storage frame.
    # Return its task ID and serialized payload.
    # Return `nil` for a malformed frame, invalid CRC, unsupported operation, or empty task ID.
    # Do not decode the payload.
    # @param entry [String] one complete physical record without the newline
    # @return [Array<(String, String)>, nil]
    def framed_record(entry)
      return unless entry.bytesize > ENTRY_CRC_HEX_WIDTH + 1
      return unless entry.getbyte(ENTRY_CRC_HEX_WIDTH) == 58 # `:`

      signature = entry.byteslice(0, ENTRY_CRC_HEX_WIDTH)
      payload = entry.byteslice((ENTRY_CRC_HEX_WIDTH + 1)..)
      operation_prefix = "#{ENTRY_OP}:"
      return unless payload.start_with?(operation_prefix)
      return unless signature == Zlib.crc32(payload).to_s(16).rjust(ENTRY_CRC_HEX_WIDTH, "0")

      id_start = operation_prefix.bytesize
      separator_index = payload.index(":", id_start)
      return unless separator_index && separator_index > id_start

      [payload.byteslice(id_start...separator_index), payload.byteslice((separator_index + 1)..)]
    end

    # Call `fsync` on the storage directory after file creation or replacement.
    # @return [void]
    def sync_storage_directory
      File.open(@storage_path.dirname, File::RDONLY, &:fsync)
    end

    # Serialize a task record as a checksummed, newline-delimited entry.
    # @param id [String] persisted task id
    # @param record [Hash] task data to serialize
    # @return [String] encoded storage entry
    def build_entry(id, record)
      entry = "#{ENTRY_OP}:#{id}:#{Marshal.dump(record).dump}"
      crc = Zlib.crc32(entry).to_s(16).rjust(ENTRY_CRC_HEX_WIDTH, "0")

      "#{crc}:#{entry}\n"
    end

    # Run an operation while holding the process-wide and file-system locks.
    # @param operation [String] action used to describe a lock timeout
    # @yieldreturn [Object] result returned by the protected operation
    # @return [Object] the block result
    # @raise [Rage::Deferred::DeadTasksLockTimeout] if the store cannot be locked
    def with_lock(operation)
      attempts = 0

      until !@locked && @lock_file.flock(File::LOCK_EX | File::LOCK_NB)
        attempts += 1

        if attempts == LOCK_MAX_ATTEMPTS
          raise Rage::Deferred::DeadTasksLockTimeout, "Could not lock the dead tasks store to #{operation} it"
        end

        # `sleep` is handled by the fiber scheduler and yields the fiber instead of the worker
        sleep [LOCK_RETRY_INTERVAL * attempts, LOCK_MAX_RETRY_INTERVAL].min
      end

      @locked = true
      active_exception = nil

      begin
        yield
      rescue Exception => e
        active_exception = e
        raise
      ensure
        begin
          @lock_file.flock(File::LOCK_UN)
        rescue
          raise unless active_exception
        ensure
          @locked = false
        end
      end
    end
  end
end
