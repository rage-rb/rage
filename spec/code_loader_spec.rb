# frozen_string_literal: true

RSpec.describe Rage::CodeLoader do
  subject { Rage.code_loader }

  let(:app_path) { "#{Dir.tmpdir}/app" }

  before do
    allow(Rage.root).to receive(:join).with("app").and_return(Pathname.new(app_path))
    FileUtils.mkdir(app_path)
  end

  after do
    FileUtils.remove_entry(app_path)
  end

  describe "check_updated!" do
    context "when there are no files" do
      it "returns false on the first call" do
        expect(subject.check_updated!).to be(false)
      end

      context "when a new file is added" do
        before do
          subject.check_updated!
          File.write("#{app_path}/test.rb", "")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when existing file is updated" do
        before do
          File.write("#{app_path}/test.rb", "")
          subject.check_updated!
          sleep 0.1
          FileUtils.touch("#{app_path}/test.rb")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when existing file is removed" do
        before do
          File.write("#{app_path}/test.rb", "")
          subject.check_updated!
          FileUtils.rm("#{app_path}/test.rb")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end
    end

    context "when there are existing files" do
      before do
        File.write("#{app_path}/test.rb", "")
        FileUtils.mkpath("#{app_path}/models/concerns")
      end

      after do
        FileUtils.remove_entry("#{app_path}/models/concerns")
      end

      context "when a new file is added" do
        before do
          subject.check_updated!
          File.write("#{app_path}/models/concerns/test.rb", "")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when existing file is updated" do
        before do
          File.write("#{app_path}/models/concerns/test.rb", "")
          subject.check_updated!
          sleep 0.1
          FileUtils.touch("#{app_path}/models/concerns/test.rb")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when existing file is removed" do
        before do
          File.write("#{app_path}/models/concerns/test.rb", "")
          subject.check_updated!
          FileUtils.rm("#{app_path}/models/concerns/test.rb")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end
    end

    context "with reload_paths configured" do
      let(:root_path) { Dir.tmpdir }
      let(:views_path) { "#{root_path}/app/views" }

      before do
        allow(Rage).to receive(:root).and_return(Pathname.new(root_path))
        FileUtils.mkpath(views_path)
        Rage.config.code_loader.reload_paths = ["app/views/**/*.haml"]
      end

      after do
        FileUtils.remove_entry(views_path)
        Rage.config.code_loader.reload_paths = []
      end

      context "when a template file is added" do
        before do
          subject.check_updated!
          File.write("#{views_path}/index.html.haml", "%h1 Hello")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when a template file is updated" do
        before do
          File.write("#{views_path}/index.html.haml", "%h1 Hello")
          subject.check_updated!
          sleep 0.1
          FileUtils.touch("#{views_path}/index.html.haml")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when a template file is removed" do
        before do
          File.write("#{views_path}/index.html.haml", "%h1 Hello")
          subject.check_updated!
          FileUtils.rm("#{views_path}/index.html.haml")
        end

        it "returns true" do
          expect(subject.check_updated!).to be(true)
        end

        it "updates internal state" do
          expect(subject.check_updated!).to be(true)
          expect(subject.check_updated!).to be(false)
        end
      end

      context "when a non-matching file is added" do
        before do
          subject.check_updated!
          File.write("#{views_path}/index.html.slim", "h1 Hello")
        end

        it "returns false" do
          expect(subject.check_updated!).to be(false)
        end
      end
    end
  end

  describe "#watch_for_reload" do
    subject(:code_loader) { described_class.new }

    let(:timer) { [] }
    let(:logger) { double(error: nil) }
    let(:daemon_file) { "#{app_path}/test_daemon.rb" }
    let(:parent_file) { "#{app_path}/application_daemon.rb" }
    let(:calls) { [] }

    before do
      File.write(daemon_file, "")
      File.write(parent_file, "")
      allow(Iodine).to receive(:run_every) { |_, &block| timer << block }
      allow(Rage).to receive(:logger).and_return(logger)
    end

    def tick
      timer.each(&:call)
    end

    def touch(path)
      time = Time.now + rand(10..1000)
      File.write(path, "") unless File.exist?(path)
      File.utime(time, time, path)
    end

    def watch(id, paths, &block)
      code_loader.watch_for_reload(id: id, paths: paths, &(block || ->(changed) { calls << [id, changed] }))
    end

    def run_callbacks
      code_loader.send(:run_watch_callbacks)
    end

    context "without a loader" do
      it "ignores the watch" do
        watch(:daemon, [daemon_file])
        touch(daemon_file)
        run_callbacks

        expect(calls).to be_empty
        expect(Iodine).not_to have_received(:run_every)
      end
    end

    context "with a loader" do
      before do
        code_loader.instance_variable_set(:@loader, double)
      end

      it "calls the callback with the changed files" do
        watch(:daemon, [daemon_file, parent_file])
        touch(parent_file)
        run_callbacks

        expect(calls).to eq([[:daemon, [parent_file]]])
      end

      it "only calls the callbacks of the changed watches" do
        watch(:daemon_1, [daemon_file])
        watch(:daemon_2, [parent_file])
        touch(parent_file)
        run_callbacks

        expect(calls).to eq([[:daemon_2, [parent_file]]])
      end

      it "doesn't call the callback if nothing changed" do
        watch(:daemon, [daemon_file])
        run_callbacks

        expect(calls).to be_empty
      end

      it "calls the callback once per change" do
        watch(:daemon, [daemon_file])
        touch(daemon_file)
        run_callbacks
        run_callbacks

        expect(calls.size).to eq(1)
      end

      it "reports deleted files as changed" do
        watch(:daemon, [daemon_file])
        File.unlink(daemon_file)
        run_callbacks

        expect(calls).to eq([[:daemon, [daemon_file]]])
      end

      it "replaces a watch with the same ID" do
        watch(:daemon, [daemon_file]) { |changed| calls << [:old, changed] }
        watch(:daemon, [parent_file]) { |changed| calls << [:new, changed] }
        touch(daemon_file)
        touch(parent_file)
        run_callbacks

        expect(calls).to eq([[:new, [parent_file]]])
      end

      it "keeps a watch that a callback registered while running" do
        watch(:daemon, [daemon_file]) do |changed|
          calls << [:old, changed]
          watch(:daemon, [daemon_file]) { |changed| calls << [:new, changed] }
        end

        touch(daemon_file)
        run_callbacks
        run_callbacks
        touch(daemon_file)
        run_callbacks

        expect(calls).to eq([[:old, [daemon_file]], [:new, [daemon_file]]])
      end

      it "lets a callback register another watch" do
        watch(:daemon, [daemon_file]) do |changed|
          calls << [:daemon, changed]
          watch(:other_daemon, [parent_file])
        end

        touch(daemon_file)
        expect { run_callbacks }.not_to raise_error
        expect(logger).not_to have_received(:error)

        touch(parent_file)
        run_callbacks
        expect(calls).to eq([[:daemon, [daemon_file]], [:other_daemon, [parent_file]]])
      end

      context "when a callback fails" do
        before do
          allow(Rage::Errors).to receive(:report)
          watch(:daemon_1, [daemon_file]) { raise "boom" }
          watch(:daemon_2, [daemon_file])
          touch(daemon_file)
          run_callbacks
        end

        it "logs and reports the error" do
          expect(logger).to have_received(:error).with(/Reload callback failed with exception: RuntimeError \(boom\)/)
          expect(Rage::Errors).to have_received(:report).with(instance_of(RuntimeError))
        end

        it "still calls the other callbacks" do
          expect(calls).to eq([[:daemon_2, [daemon_file]]])
        end

        it "doesn't retry the callback until the files change again" do
          run_callbacks
          expect(Rage::Errors).to have_received(:report).once
        end
      end

      it "doesn't start the background reload if reloading is disabled" do
        watch(:daemon, [daemon_file])
        expect(Iodine).not_to have_received(:run_every)
      end
    end

    context "with reloading enabled" do
      before do
        code_loader.instance_variable_set(:@loader, double)
        code_loader.instance_variable_set(:@reloading_enabled, true)
        # a successful reload runs the watch callbacks
        allow(code_loader).to receive(:reload) { run_callbacks }
        code_loader.check_updated!
        watch(:daemon, [daemon_file])
      end

      it "starts one background timer" do
        watch(:other_daemon, [parent_file])
        expect(Iodine).to have_received(:run_every).once
      end

      it "reloads the code in the background when a watched file changes" do
        tick
        touch(daemon_file)
        tick
        tick

        expect(code_loader).to have_received(:reload).once
        expect(calls).to eq([[:daemon, [daemon_file]]])
      end

      it "ignores changes to other files" do
        touch("#{app_path}/test_controller.rb")
        tick

        expect(code_loader).not_to have_received(:reload)
      end

      it "syncs the request-time change tracking after a successful reload" do
        touch(daemon_file)
        tick

        expect(code_loader.check_updated!).to be(false)
      end

      it "doesn't start a reload while another one is in progress" do
        code_loader.instance_variable_set(:@reload_in_progress, true)
        touch(daemon_file)
        tick

        expect(code_loader).not_to have_received(:reload)
      end

      context "when the reload fails" do
        before do
          allow(code_loader).to receive(:reload).and_raise(SyntaxError, "routes.rb: unexpected end-of-input")
          touch(daemon_file)
          tick
        end

        it "logs the error" do
          expect(logger).to have_received(:error).with(/Failed to reload code: SyntaxError/)
        end

        it "lets the next request retry the reload" do
          expect(code_loader.check_updated!).to be(true)
          expect(code_loader.check_updated!).to be(false)
        end

        it "doesn't retry the reload in the background until the files change again" do
          tick
          tick
          expect(code_loader).to have_received(:reload).once

          touch(daemon_file)
          tick
          expect(code_loader).to have_received(:reload).twice
        end
      end
    end
  end

  describe "#reload" do
    subject(:code_loader) { described_class.new }

    it "runs the callbacks of the changed watches" do
      code_loader.instance_variable_set(:@loader, double(reload: nil))
      allow(Rage.__router).to receive(:reset_routes)
      allow(code_loader).to receive(:load)
      allow(code_loader).to receive(:reload_components)
      allow(Rage.config).to receive(:run_hooks_for)

      file = "#{app_path}/test_daemon.rb"
      File.write(file, "")
      changes = []
      code_loader.watch_for_reload(id: :daemon, paths: [file]) { |changed| changes << changed }
      File.utime(Time.now + 100, Time.now + 100, file)

      code_loader.reload

      expect(changes).to eq([[file]])
    end
  end

  describe "#reloadable?" do
    subject(:code_loader) { described_class.new }

    it "returns nil without a loader" do
      expect(code_loader.reloadable?("TestDaemon")).to be_nil
    end

    it "delegates to the loader" do
      loader = double
      allow(loader).to receive(:unloadable_cpath?).with("TestDaemon").and_return(true)
      code_loader.instance_variable_set(:@loader, loader)

      expect(code_loader.reloadable?("TestDaemon")).to be(true)
    end
  end
end
