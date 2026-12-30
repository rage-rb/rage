# frozen_string_literal: true

RSpec.describe Rage do
  describe ".application" do
    let(:config) { Rage::Configuration.new }

    before do
      allow(Rage).to receive(:config).and_return(config)
    end

    context "when called without a fiber scheduler" do
      it "includes FiberWrapper in the middleware stack" do
        allow(Fiber).to receive(:scheduler).and_return(nil)
        expect(Rage.application).to be_a(Rage::FiberWrapper)
      end
    end

    context "when called from the root fiber" do
      it "includes FiberWrapper in the middleware stack" do
        allow(Fiber).to receive(:scheduler).and_return(double(root_fiber: Fiber.current))
        expect(Rage.application).to be_a(Rage::FiberWrapper)
      end
    end

    context "when called from a non-root fiber" do
      it "excludes FiberWrapper from the middleware stack" do
        allow(Fiber).to receive(:scheduler).and_return(double(root_fiber: Fiber.current))

        Fiber.new {
          expect(Rage.application).not_to be_a(Rage::FiberWrapper)
        }.resume
      end
    end
  end
end

RSpec.describe Rage::Configuration do
  describe "#log_context" do
    subject { described_class.new.log_context }

    describe "#push" do
      context "with no objects" do
        it "returns empty array" do
          expect(subject.objects).to eq([])
        end

        it "allows to add a Hash" do
          context = { user_id: 12345 }
          subject << context

          expect(subject.objects).to eq([context])
        end

        it "allows to add a proc" do
          context = -> { { user_id: 12345 } }
          subject << context

          expect(subject.objects).to eq([context])
        end

        it "allows to add a callable" do
          context_class = Data.define do
            def call
            end
          end
          context = context_class.new
          subject << context

          expect(subject.objects).to eq([context])
        end

        it "allows to add an array" do
          context = [{ account_id: 1 }, { profile_id: 2 }]
          subject << context

          expect(subject.objects).to eq([context[0], context[1]])
        end

        it "removes duplicates" do
          context = [{ account_id: 1 }, { profile_id: 2 }]
          subject << { account_id: 1 } << context

          expect(subject.objects).to eq([context[0], context[1]])
        end
      end

      context "with existing objects" do
        before do
          subject << initial_context
        end

        let(:initial_context) { { account_id: 678 } }

        it "allows to add an object" do
          context = -> { { user_id: 12345 } }
          subject << context

          expect(subject.objects).to eq([initial_context, context])
        end

        it "allows to re-add existing object" do
          subject << initial_context
          expect(subject.objects).to eq([initial_context])
        end
      end

      context "with an invalid object" do
        it "raises an error" do
          expect {
            subject << Class
          }.to raise_error(ArgumentError)

          expect(subject.objects).to be_empty
        end
      end

      context "with an array with invalid object" do
        it "raises an error" do
          expect {
            subject << Class
          }.to raise_error(ArgumentError)

          expect(subject.objects).to be_empty
        end
      end
    end

    describe "#delete" do
      let(:context_1) { { user_id: 1 } }
      let(:context_2) { { account_id: 2 } }
      let(:context_3) { { profile_id: 3 } }

      before do
        subject << context_1 << context_2 << context_3
      end

      it "allows to delete an object" do
        subject.delete(context_2)
        expect(subject.objects).to eq([context_1, context_3])
      end

      it "accepts non-existent objects" do
        subject.delete({})
        expect(subject.objects).to eq([context_1, context_2, context_3])
      end
    end

    describe "#__finalize" do
      let(:config) { described_class.new }

      context "with no context" do
        it "doesn't call log processor" do
          expect(Rage.__log_processor).not_to receive(:add_custom_context)
          config.__finalize
        end

        it "doesn't call logger" do
          allow(Rage.__log_processor).to receive(:dynamic_context).and_return(:test_dynamic_context)
          config.__finalize
          expect(config.logger.dynamic_context).to be_nil
        end
      end

      context "with empty context" do
        before do
          config.log_context << {}
          config.log_context.delete({})
        end

        it "calls log processor with an empty array" do
          expect(Rage.__log_processor).to receive(:add_custom_context).with([])
          config.__finalize
        end

        it "calls logger" do
          allow(Rage.__log_processor).to receive(:dynamic_context).and_return(:test_dynamic_context)
          config.__finalize
          expect(config.logger.dynamic_context).to eq(:test_dynamic_context)
        end
      end

      context "with non-empty context" do
        before do
          config.log_context << context
        end

        let(:context) { { user_id: 123 } }

        it "calls log processor with an empty array" do
          expect(Rage.__log_processor).to receive(:add_custom_context).with([context])
          config.__finalize
        end

        it "calls logger" do
          allow(Rage.__log_processor).to receive(:dynamic_context).and_return(:test_dynamic_context)
          config.__finalize
          expect(config.logger.dynamic_context).to eq(:test_dynamic_context)
        end
      end
    end

    describe "#objects" do
      it "doesn't allow direct modifications of context" do
        context = { user_id: 12345 }
        subject << context

        subject.objects.clear

        expect(subject.objects).to eq([context])
      end
    end
  end

  describe "#log_tags" do
    subject { described_class.new.log_tags }

    describe "#push" do
      context "with no objects" do
        it "returns empty array" do
          expect(subject.objects).to eq([])
        end

        it "allows to add a string" do
          subject << "v1.2.3"

          expect(subject.objects).to eq(["v1.2.3"])
        end

        it "allows to add a proc" do
          tag = -> { "v1.2.3" }
          subject << tag

          expect(subject.objects).to eq([tag])
        end

        it "allows to add a callable" do
          tag_class = Data.define do
            def call
            end
          end
          tag = tag_class.new
          subject << tag

          expect(subject.objects).to eq([tag])
        end

        it "allows to add an array" do
          tags = ["v1.2.3", "admin_api"]
          subject << tags

          expect(subject.objects).to eq([tags[0], tags[1]])
        end
      end

      context "with existing objects" do
        before do
          subject << initial_tag
        end

        let(:initial_tag) { "v1.2.3" }

        it "allows to add an object" do
          tag = -> { "admin_api" }
          subject << tag

          expect(subject.objects).to eq([initial_tag, tag])
        end

        it "allows to re-add existing object" do
          subject << initial_tag
          expect(subject.objects).to eq([initial_tag])
        end
      end

      context "with an invalid object" do
        it "raises an error" do
          expect {
            subject << Class
          }.to raise_error(ArgumentError)

          expect(subject.objects).to be_empty
        end
      end

      context "with an array with invalid object" do
        it "raises an error" do
          expect {
            subject << Class
          }.to raise_error(ArgumentError)

          expect(subject.objects).to be_empty
        end
      end
    end

    describe "#delete" do
      let(:tag_1) { "v1.2.3" }
      let(:tag_2) { "admin_api" }
      let(:tag_3) { "staging" }

      before do
        subject << tag_1 << tag_2 << tag_3
      end

      it "allows to delete an object" do
        subject.delete(tag_2)
        expect(subject.objects).to eq([tag_1, tag_3])
      end

      it "accepts non-existent objects" do
        subject.delete("")
        expect(subject.objects).to eq([tag_1, tag_2, tag_3])
      end
    end

    describe "#__finalize" do
      let(:config) { described_class.new }

      context "with no tags" do
        it "doesn't call log processor" do
          expect(Rage.__log_processor).not_to receive(:add_custom_tags)
          config.__finalize
        end

        it "doesn't call logger" do
          allow(Rage.__log_processor).to receive(:dynamic_tags).and_return(:test_dynamic_tags)
          config.__finalize
          expect(config.logger.dynamic_tags).to be_nil
        end
      end

      context "with empty tags" do
        before do
          config.log_tags << ""
          config.log_tags.delete("")
        end

        it "calls log processor with an empty array" do
          expect(Rage.__log_processor).to receive(:add_custom_tags).with([])
          config.__finalize
        end

        it "calls logger" do
          allow(Rage.__log_processor).to receive(:dynamic_tags).and_return(:test_dynamic_tags)
          config.__finalize
          expect(config.logger.dynamic_tags).to eq(:test_dynamic_tags)
        end
      end

      context "with non-empty tags" do
        before do
          config.log_tags << "staging"
        end

        it "calls log processor with an empty array" do
          expect(Rage.__log_processor).to receive(:add_custom_tags).with(["staging"])
          config.__finalize
        end

        it "calls logger" do
          allow(Rage.__log_processor).to receive(:dynamic_tags).and_return(:test_dynamic_tags)
          config.__finalize
          expect(config.logger.dynamic_tags).to eq(:test_dynamic_tags)
        end
      end
    end

    describe "#objects" do
      it "doesn't allow direct modifications of tags" do
        subject << "staging"
        subject.objects.clear

        expect(subject.objects).to eq(["staging"])
      end
    end
  end

  describe "#log_redact_keys=" do
    let(:config) { described_class.new }

    it "passes normalized keys to existing logger" do
      logger = Rage::Logger.new(nil)
      config.logger = logger

      config.log_redact_keys = [:password, "token", :password, ""]
      config.__finalize

      expect(logger.log_redact_keys).to eq(["password", "token"])
    end

    it "applies current keys when logger is assigned later" do
      logger = Rage::Logger.new(nil)
      config.log_redact_keys = [:password, "token"]

      config.logger = logger
      config.__finalize

      expect(logger.log_redact_keys).to eq(["password", "token"])
    end

    it "clears current keys with nil" do
      logger = Rage::Logger.new(nil)
      config.logger = logger
      config.log_redact_keys = [:password]

      config.log_redact_keys = nil

      expect(logger.log_redact_keys).to be_nil
    end

    it "raises an error for invalid objects" do
      expect {
        config.log_redact_keys = [proc {}]
      }.to raise_error(ArgumentError, "log redact keys have to be strings or symbols")
    end

    it "concats keys" do
      logger = Rage::Logger.new(nil)
      config.logger = logger
      config.log_redact_keys = [:password]
      config.__finalize

      config.log_redact_keys += [:email]
      config.__finalize

      expect(logger.log_redact_keys).to eq(["password", "email"])
    end

    it "initializes keys via concatenation" do
      logger = Rage::Logger.new(nil)
      config.logger = logger
      config.log_redact_keys += [:password, :email]
      config.__finalize

      expect(logger.log_redact_keys).to eq(["password", "email"])
    end
  end

  describe "#logger" do
    subject { described_class.new }

    context "with nil" do
      it "correctly sets logger" do
        subject.logger = nil
        expect(subject.logger).to be_nil

        subject.__finalize
        expect(subject.logger).to be_a(Rage::Logger)
      end
    end

    context "with Rage::Logger" do
      it "correctly sets logger" do
        logger = Rage::Logger.new(nil)
        subject.logger = logger
        expect(subject.logger).to equal(logger)
      end
    end

    context "with callable" do
      it "correctly sets logger" do
        logger = proc {}
        subject.logger = logger

        expect(subject.logger).to be_a(Rage::Logger)
        expect(subject.logger.external_logger).to be_a(Rage::Logger::External::Dynamic)
        expect(subject.logger.external_logger.wrapped).to equal(logger)
      end
    end

    context "with logger" do
      it "correctly sets logger" do
        logger = ::Logger.new(nil)
        subject.logger = logger

        expect(subject.logger).to be_a(Rage::Logger)
        expect(subject.logger.external_logger).to be_a(Rage::Logger::External::Static)
        expect(subject.logger.external_logger.wrapped).to equal(logger)
      end
    end

    context "with invalid logger" do
      it "raises an error" do
        expect {
          subject.logger = "test"
        }.to raise_error(ArgumentError)
      end
    end

    context "with missing methods" do
      let(:logger_class) do
        Class.new do
          def debug(_) = true
          def warn(_) = true
          def error(_) = true
          def fatal(_) = true
          def unknown(_) = true
        end
      end

      it "raises an error" do
        expect {
          subject.logger = logger_class.new
        }.to raise_error(ArgumentError)
      end
    end

    context "with formatter set" do
      it "prints a warning" do
        subject.logger = proc {}
        subject.log_formatter = proc {}

        expect {
          subject.__finalize
        }.to output(/changing the log formatter via `config.log_formatter=` has no effect/).to_stdout
      end
    end
  end

  describe "MiddlewareRegistry" do
    subject { described_class::MiddlewareRegistry.new }

    context "#use" do
      context "with no middleware" do
        it "correctly adds a middleware" do
          subject.use :test_middleware
          expect(subject.objects).to match([[:test_middleware, anything, anything]])
        end

        context "with one middleware" do
          before do
            subject.use :first_middleware
          end

          it "correctly adds a middleware" do
            subject.use :second_middleware

            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end
        end

        context "with two middleware" do
          before do
            subject.use :first_middleware
            subject.use :second_middleware
          end

          it "correctly adds a middleware" do
            subject.use :third_middleware

            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything],
              [:third_middleware, anything, anything]
            ])
          end
        end

        context "with arguments" do
          it "correctly adds a middleware" do
            test_block = proc {}
            subject.use :test_middleware, 11, 22, 33, &test_block

            expect(subject.objects).to match([[:test_middleware, [11, 22, 33], test_block]])
          end
        end
      end
    end

    context "#insert_before" do
      context "with no middleware" do
        context "with index" do
          it "correctly adds a middleware before 0" do
            subject.insert_before(0, :test_middleware)
            expect(subject.objects).to match([[:test_middleware, anything, anything]])
          end

          it "checks for existing index" do
            expect {
              subject.insert_before(-1, :test_middleware)
            }.to raise_error(ArgumentError, /Could not find middleware at index -1/)
          end
        end

        context "with middleware" do
          it "checks for existing middleware" do
            expect {
              subject.insert_before(:first_middleware, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find `first_middleware`/)
          end
        end
      end

      context "with one middleware" do
        before do
          subject.use :first_middleware
        end

        context "with index" do
          it "correctly adds a middleware before 0" do
            subject.insert_before(0, :second_middleware)
            expect(subject.objects).to match([
              [:second_middleware, anything, anything],
              [:first_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware before -1" do
            subject.insert_before(-1, :second_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "raises error with incorrect index" do
            expect {
              subject.insert_before(10, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find middleware at index 10/)
          end
        end

        context "with middleware" do
          it "correctly adds a middleware before existing middleware" do
            subject.insert_before(:first_middleware, :second_middleware)
            expect(subject.objects).to match([
              [:second_middleware, anything, anything],
              [:first_middleware, anything, anything]
            ])
          end

          it "checks for existing middleware" do
            expect {
              subject.insert_before(:third_middleware, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find `third_middleware`/)
          end
        end
      end

      context "with two middleware" do
        before do
          subject.use :first_middleware
          subject.use :second_middleware
        end

        context "with index" do
          it "correctly adds a middleware before 0" do
            subject.insert_before(0, :third_middleware)
            expect(subject.objects).to match([
              [:third_middleware, anything, anything],
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware before -1" do
            subject.insert_before(-1, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything],
              [:third_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware before 1" do
            subject.insert_before(1, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:third_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end
        end

        context "with middleware" do
          it "correctly adds a middleware before existing middleware" do
            subject.insert_before(:second_middleware, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:third_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware before existing middleware" do
            subject.insert_before(:first_middleware, :third_middleware)
            expect(subject.objects).to match([
              [:third_middleware, anything, anything],
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end
        end
      end
    end

    context "#insert_after" do
      context "with no middleware" do
        context "with index" do
          it "correctly adds a middleware before 0" do
            subject.insert_after(0, :test_middleware)
            expect(subject.objects).to match([[:test_middleware, anything, anything]])
          end

          it "checks for existing index" do
            expect {
              subject.insert_after(-1, :test_middleware)
            }.to raise_error(ArgumentError, /Could not find middleware at index -1/)
          end
        end

        context "with middleware" do
          it "checks for existing middleware" do
            expect {
              subject.insert_after(:first_middleware, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find `first_middleware`/)
          end
        end
      end

      context "with one middleware" do
        before do
          subject.use :first_middleware
        end

        context "with index" do
          it "correctly adds a middleware after 0" do
            subject.insert_after(0, :second_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware after -1" do
            subject.insert_after(-1, :second_middleware)
            expect(subject.objects).to match([
              [:second_middleware, anything, anything],
              [:first_middleware, anything, anything]
            ])
          end

          it "raises error with incorrect index" do
            expect {
              subject.insert_after(10, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find middleware at index 10/)
          end
        end

        context "with middleware" do
          it "correctly adds a middleware after existing middleware" do
            subject.insert_after(:first_middleware, :second_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "checks for existing middleware" do
            expect {
              subject.insert_after(:third_middleware, :second_middleware)
            }.to raise_error(ArgumentError, /Could not find `third_middleware`/)
          end
        end
      end

      context "with two middleware" do
        before do
          subject.use :first_middleware
          subject.use :second_middleware
        end

        context "with index" do
          it "correctly adds a middleware after 0" do
            subject.insert_after(0, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:third_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware after -1" do
            subject.insert_after(-1, :third_middleware)
            expect(subject.objects).to match([
              [:third_middleware, anything, anything],
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware after 1" do
            subject.insert_after(1, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything],
              [:third_middleware, anything, anything]
            ])
          end
        end

        context "with middleware" do
          it "correctly adds a middleware after existing middleware" do
            subject.insert_after(:second_middleware, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:second_middleware, anything, anything],
              [:third_middleware, anything, anything]
            ])
          end

          it "correctly adds a middleware after existing middleware" do
            subject.insert_after(:first_middleware, :third_middleware)
            expect(subject.objects).to match([
              [:first_middleware, anything, anything],
              [:third_middleware, anything, anything],
              [:second_middleware, anything, anything]
            ])
          end
        end
      end
    end

    context "#include?" do
      context "with no middleware" do
        it "correctly checks if a middleware is in the stack" do
          expect(subject).not_to include(:first_middleware)
        end
      end

      context "with existing middleware" do
        before do
          subject.use :first_middleware
        end

        it "correctly checks if a middleware is in the stack" do
          expect(subject).to include(:first_middleware)
        end

        it "correctly checks if a middleware is not in the stack" do
          expect(subject).not_to include(:second_middleware)
        end
      end

      context "with arguments" do
        before do
          subject.use :first_middleware, 111 do
          end
        end

        it "correctly checks if a middleware is in the stack" do
          expect(subject).to include(:first_middleware)
        end
      end
    end

    context "#delete" do
      context "with no middleware" do
        it "doesn't raise error" do
          expect {
            subject.delete :test_middleware
          }.not_to raise_error
        end
      end

      context "with existing middleware" do
        before do
          subject.use :first_middleware
        end

        it "correctly deletes existing middleware" do
          subject.delete :first_middleware
          expect(subject.objects).to be_empty
        end

        it "doesn't raise with unknown middleware" do
          subject.delete :second_middleware
          expect(subject.objects).to match([[:first_middleware, anything, anything]])
        end
      end

      context "with duplicates" do
        before do
          subject.use :first_middleware
          subject.use :second_middleware
          subject.use :first_middleware, 111 do
          end
        end

        it "correctly deletes existing middleware" do
          subject.delete :first_middleware
          expect(subject.objects).to match([[:second_middleware, anything, anything]])
        end
      end
    end
  end

  describe "Middleware" do
    subject { described_class::Middleware.new }

    context "with new object" do
      it "returns default middleware" do
        expect(subject.middlewares).to eq([[Rage::FiberWrapper]])
      end

      it "allows to add middleware" do
        subject.use :new_middleware
        expect(subject.middlewares).to match([[Rage::FiberWrapper], [:new_middleware, anything, anything]])
      end

      it "allows to append middleware" do
        subject.insert_after(Rage::FiberWrapper, :new_middleware)
        expect(subject.middlewares).to match([[Rage::FiberWrapper], [:new_middleware, anything, anything]])
      end

      it "allows to prepend middleware" do
        expect {
          subject.insert_before(Rage::FiberWrapper, :new_middleware)
        }.to output(/WARNING: inserting the `new_middleware` middleware before `Rage::FiberWrapper` may cause undefined behavior/).to_stdout

        expect(subject.middlewares).to match([[:new_middleware, anything, anything], [Rage::FiberWrapper]])
      end
    end
  end

  describe "Middleware#allow_outside_request_fiber!" do
    subject { described_class.new.middleware }

    it "suppresses warning when inserting middleware before FiberWrapper" do
      expect {
        subject.allow_outside_request_fiber! do
          subject.insert_before(0, :static_middleware)
        end
      }.not_to output.to_stdout

      expect(subject.middlewares).to match([[:static_middleware, anything, anything], [Rage::FiberWrapper]])
    end

    it "allows multiple middleware insertions within the block" do
      expect {
        subject.allow_outside_request_fiber! do
          subject.insert_before(0, :first_middleware)
          subject.insert_before(0, :second_middleware)
        end
      }.not_to output.to_stdout

      expect(subject.middlewares).to match([
        [:second_middleware, anything, anything],
        [:first_middleware, anything, anything],
        [Rage::FiberWrapper]
      ])
    end

    it "restores warning suppression after block completes" do
      subject.allow_outside_request_fiber! do
        subject.insert_before(0, :first_middleware)
      end

      # Use a new middleware instance to verify warning triggers when FiberWrapper is at index 0
      new_middleware = described_class.new.middleware
      expect {
        new_middleware.insert_before(0, :new_middleware)
      }.to output(/WARNING/).to_stdout
    end

    it "restores warning even if block raises an exception" do
      expect {
        subject.allow_outside_request_fiber! do
          raise "test error"
        end
      }.to raise_error("test error")

      # Use a new middleware instance to verify warning triggers when FiberWrapper is at index 0
      new_middleware = described_class.new.middleware
      expect {
        new_middleware.insert_before(0, :new_middleware)
      }.to output(/WARNING/).to_stdout
    end

    it "works with insert_before using index 0" do
      expect {
        subject.allow_outside_request_fiber! do
          subject.insert_before(0, :static_middleware)
        end
      }.not_to output.to_stdout
    end

    it "works with insert_before using Rage::FiberWrapper" do
      expect {
        subject.allow_outside_request_fiber! do
          subject.insert_before(Rage::FiberWrapper, :static_middleware)
        end
      }.not_to output.to_stdout
    end
  end

  describe "Rack::Events" do
    subject { config.__finalize }

    let(:config) { described_class.new }

    context "without Rack::Events" do
      it "doesn't add Rage::BodyFinalizer" do
        subject
        expect(config.middleware).not_to include(Rage::BodyFinalizer)
      end
    end

    context "with Rack::Events" do
      before do
        stub_const("Rack::Events", double)
      end

      context "if Rack::Events is in middleware stack" do
        before do
          config.middleware.use Rack::Events
        end

        it "adds Rage::BodyFinalizer" do
          subject
          expect(config.middleware).to include(Rage::BodyFinalizer)
        end

        it "places Rage::BodyFinalizer before Rack::Events" do
          subject

          rack_events_index = config.middleware.objects.index { |middleware, _, _| middleware == Rack::Events }
          body_finalizer_index = config.middleware.objects.index { |middleware, _, _| middleware == Rage::BodyFinalizer }

          expect(body_finalizer_index).to be < rack_events_index
        end
      end

      context "if Rack::Events is not in middleware stack" do
        it "doesn't add Rage::BodyFinalizer" do
          subject
          expect(config.middleware).not_to include(Rage::BodyFinalizer)
        end
      end

      context "if Rack::Events is moved" do
        before do
          config.middleware.use proc {}
          config.middleware.use proc {}
          config.middleware.use Rack::Events
        end

        it "updates the position of Rage::BodyFinalizer" do
          config.__finalize
          config.middleware.delete(Rack::Events)
          config.middleware.insert_after(0, Rack::Events)
          config.__finalize

          rack_events_index = config.middleware.objects.index { |middleware, _, _| middleware == Rack::Events }
          body_finalizer_index = config.middleware.objects.index { |middleware, _, _| middleware == Rage::BodyFinalizer }

          expect(body_finalizer_index).to be < rack_events_index
        end
      end
    end
  end

  describe "#deferred" do
    describe "#adopt_orphaned_tasks" do
      subject { described_class.new.deferred.adopt_orphaned_tasks }

      context "when the app does not set it in development" do
        before { allow(Rage).to receive(:env).and_return(double(development?: true)) }

        it "returns true" do
          expect(subject).to be(true)
        end
      end

      context "when the app does not set it outside development" do
        before { allow(Rage).to receive(:env).and_return(double(development?: false)) }

        it "returns false" do
          expect(subject).to be(false)
        end
      end
    end

    describe "#adopt_orphaned_tasks=" do
      # Run in a new process, because this one has already loaded `Rage::Deferred`.
      def deferred_loaded?(env, config)
        script = "require 'rage/all'; Rage.configure { #{config} }; print Rage.autoload?(:Deferred).nil?"
        output = IO.popen({ "RAGE_ENV" => env }, [RbConfig.ruby, "-e", script], &:read)
        raise "the new process failed" unless $?.success?

        output == "true"
      end

      context "when adoption is turned on in development" do
        it "loads `Rage::Deferred`" do
          expect(deferred_loaded?("development", "config.deferred.adopt_orphaned_tasks = true")).to be(true)
        end
      end

      context "when adoption is turned on in production" do
        it "loads `Rage::Deferred`" do
          expect(deferred_loaded?("production", "config.deferred.adopt_orphaned_tasks = true")).to be(true)
        end
      end

      context "when adoption is turned off" do
        it "does not load `Rage::Deferred`" do
          expect(deferred_loaded?("development", "config.deferred.adopt_orphaned_tasks = false")).to be(false)
        end
      end

      context "when the app does not set the key in development" do
        it "does not load `Rage::Deferred`" do
          expect(deferred_loaded?("development", "")).to be(false)
        end
      end
    end

    describe "#backend" do
      subject { described_class.new.deferred }

      context "when adoption is turned on with the `nil` backend" do
        it "creates the backend" do
          subject.adopt_orphaned_tasks = true
          subject.backend = nil

          expect(subject.backend).to be_a(Rage::Deferred::Backends::Nil)
        end
      end

      context "when adoption is turned off in development" do
        before { allow(Rage).to receive(:env).and_return(double(development?: true)) }

        it "creates the backend with adoption off" do
          subject.adopt_orphaned_tasks = false

          expect(Rage::Deferred::Backends::Disk).to receive(:new).with(hash_including(adopt_orphaned_tasks: false)).once
          subject.backend
        end
      end

      context "when adoption is turned on outside development" do
        before { allow(Rage).to receive(:env).and_return(double(development?: false)) }

        it "keeps the value set before `backend=`" do
          subject.adopt_orphaned_tasks = true
          subject.backend = :disk, { path: "my_storage" }

          expect(Rage::Deferred::Backends::Disk).to receive(:new).
            with(hash_including(path: Pathname.new("my_storage"), adopt_orphaned_tasks: true)).once
          subject.backend
        end

        it "uses the value set after `backend=`" do
          subject.backend = :disk, { path: "my_storage" }
          subject.adopt_orphaned_tasks = true

          expect(Rage::Deferred::Backends::Disk).to receive(:new).
            with(hash_including(path: Pathname.new("my_storage"), adopt_orphaned_tasks: true)).once
          subject.backend
        end
      end
    end

    context "#enqueue_middleware" do
      subject { described_class.new.deferred.enqueue_middleware }

      it "adds a middleware" do
        middleware_class = Class.new do
          def call
          end
        end

        expect { subject.use(middleware_class) }.to change { subject.objects }.to([[middleware_class, [], nil]])
      end

      it "adds a middleware with arguments" do
        middleware_class = Class.new do
          def call
          end
        end

        expect {
          subject.use(middleware_class, option_1: 11, option_2: 222) do
          end
        }.to change {
          subject.objects
        }.to([[middleware_class, [{ option_1: 11, option_2: 222 }], instance_of(Proc)]])
      end

      it "doesn't accept instances" do
        middleware_class = Class.new do
          def call
          end
        end

        expect { subject.use(middleware_class.new) }.to raise_error(ArgumentError, /has to be a class/)
      end

      it "doesn't accept classes without the call method" do
        middleware_class = Class.new
        expect { subject.use(middleware_class) }.to raise_error(ArgumentError, /has to implement the `#call` method/)
      end
    end

    context "#perform_middleware" do
      subject { described_class.new.deferred.perform_middleware }

      it "adds a middleware" do
        middleware_class = Class.new do
          def call
          end
        end

        expect { subject.use(middleware_class) }.to change { subject.objects }.to([[middleware_class, anything, anything]])
      end

      it "adds a middleware with arguments" do
        middleware_class = Class.new do
          def call
          end
        end

        expect {
          subject.use(middleware_class, option_1: 11, option_2: 222) do
          end
        }.to change {
          subject.objects
        }.to([[middleware_class, [{ option_1: 11, option_2: 222 }], instance_of(Proc)]])
      end

      it "doesn't accept instances" do
        middleware_class = Class.new do
          def call
          end
        end

        expect { subject.use(middleware_class.new) }.to raise_error(ArgumentError, /has to be a class/)
      end

      it "doesn't accept classes without the call method" do
        middleware_class = Class.new
        expect { subject.use(middleware_class) }.to raise_error(ArgumentError, /has to implement the `#call` method/)
      end
    end
  end

  describe "#telemetry" do
    subject { described_class.new.telemetry }

    context "with no telemetry handlers" do
      it "returns empty object" do
        expect(subject.handlers_map).to be_empty
        expect(subject.handlers_map["controller.action.process"]).to be_nil
      end
    end

    context "with one telemetry handler" do
      let(:handler) do
        Class.new(Rage::Telemetry::Handler) do
          handle "controller.action.process", with: :test_handler

          def test_handler
          end
        end
      end

      it "correctly adds handler" do
        handler_instance = handler.new

        subject.use(handler_instance)

        expect(subject.handlers_map).to eq({
          "controller.action.process" => [Rage::Telemetry::HandlerRef[handler_instance, :test_handler]]
        })
      end
    end

    context "with multiple telemetry handlers" do
      let(:handler_1) do
        Class.new(Rage::Telemetry::Handler) do
          handle "controller.action.process", with: :test_handler_1

          def test_handler_1
          end
        end
      end

      let(:handler_2) do
        Class.new(Rage::Telemetry::Handler) do
          handle "controller.action.process", with: :test_handler_2
          handle "events.event.publish", with: :test_handler_3

          def test_handler_2
          end

          def test_handler_3
          end
        end
      end

      it "correctly adds handlers" do
        handler_instance_1 = handler_1.new
        handler_instance_2 = handler_2.new

        subject.use(handler_instance_1)
        subject.use(handler_instance_2)

        expect(subject.handlers_map).to eq({
          "controller.action.process" => [
            Rage::Telemetry::HandlerRef[handler_instance_1, :test_handler_1],
            Rage::Telemetry::HandlerRef[handler_instance_2, :test_handler_2]
          ],
          "events.event.publish" => [
            Rage::Telemetry::HandlerRef[handler_instance_2, :test_handler_3]
          ]
        })
      end
    end

    context "with handler class" do
      let(:handler) do
        Class.new(Rage::Telemetry::Handler) do
          handle "controller.action.process", with: :test_handler

          def self.test_handler
          end
        end
      end

      it "correctly adds handler" do
        subject.use(handler)

        expect(subject.handlers_map).to eq({
          "controller.action.process" => [Rage::Telemetry::HandlerRef[handler, :test_handler]]
        })
      end
    end

    context "with no handler methods" do
      let(:handler) do
        Class.new(Rage::Telemetry::Handler) do
        end
      end

      context "with handler class" do
        it "raises an exception" do
          expect {
            subject.use(handler)
          }.to raise_error(/does not define any handlers/)
        end
      end

      context "with handler instance" do
        it "raises an exception" do
          expect {
            subject.use(handler.new)
          }.to raise_error(/does not define any handlers/)
        end
      end
    end

    context "with incorrect handler" do
      let(:handler) do
        Class.new
      end

      context "with handler class" do
        it "raises an exception" do
          expect {
            subject.use(handler)
          }.to raise_error(/should inherit `Rage::Telemetry::Handler`/)
        end
      end

      context "with handler instance" do
        it "raises an exception" do
          expect {
            subject.use(handler.new)
          }.to raise_error(/should inherit `Rage::Telemetry::Handler`/)
        end
      end
    end

    context "with incorrect handler method" do
      let(:handler) do
        Class.new(Rage::Telemetry::Handler) do
          handle "controller.action.process", with: :test_handler
        end
      end

      context "with handler class" do
        it "raises an exception" do
          expect {
            subject.use(handler)
          }.to raise_error(/does not implement the `test_handler` handler method/)
        end
      end

      context "with handler instance" do
        it "raises an exception" do
          expect {
            subject.use(handler.new)
          }.to raise_error(/does not implement the `test_handler` handler method/)
        end
      end
    end
  end

  describe "#session" do
    subject { described_class.new.session }

    context "#key" do
      it "returns nil by default" do
        expect(subject.key).to be_nil
      end

      it "persists configuration" do
        subject.key = "_my_test"
        expect(subject.key).to eq("_my_test")
      end
    end
  end

  describe "#pubsub" do
    require "redis-client"

    subject { described_class.new.pubsub }

    context "with no config" do
      it "doesn't initialize the adapter" do
        expect(subject.adapter).to be_nil
      end

      it "returns empty config" do
        expect(subject.config).to eq({})
      end

      it "returns empty adapter config" do
        expect(subject.adapter_config).to eq({})
      end

      it "doesn't initialize the adapter" do
        expect(Rage::PubSub::Adapters::Redis).not_to receive(:new)
        subject
      end
    end

    context "with config" do
      before do
        allow(Rage.root).to receive(:join).with("config/pubsub.yml").and_return(Pathname.new(config_file))

        allow(RedisClient).to receive(:config).and_return(double(new_client: mock_redis))
        allow(mock_redis).to receive(:call).with("INFO").and_return("redis_version:7.0.5")
        allow(mock_redis).to receive(:close)
      end

      after do
        config_file.close
        File.unlink(config_file.path)
      end

      let(:mock_redis) { instance_double(RedisClient) }
      let(:config_file) do
        Tempfile.create.tap do |f|
          f.puts(config)
          f.rewind
        end
      end

      context "with env config" do
        let(:config) do
          <<~YAML
            development:
              adapter: redis
              url: redis://localhost:6370
              pool_timeout: 0.1
          YAML
        end

        it "returns an adapter" do
          allow(Rage::Internal).to receive(:pick_a_worker)
          expect(subject.adapter).to be_an_instance_of(Rage::PubSub::Adapters::Redis)
        end

        it "caches the adapter" do
          expect(Rage::PubSub::Adapters::Redis).to receive(:new).once
          2.times { subject.adapter }
        end

        it "passes config to the adapter" do
          expect(Rage::PubSub::Adapters::Redis).to receive(:new).with({
            url: "redis://localhost:6370",
            pool_timeout: 0.1
          })

          subject
        end
      end

      context "with ERB" do
        let(:config) do
          <<~YAML
            development:
              adapter: redis
              pool_timeout: <%= 1 + 2 %>
          YAML
        end

        it "correctly parses the config" do
          expect(Rage::PubSub::Adapters::Redis).to receive(:new).with({ pool_timeout: 3 })
          subject
        end
      end

      context "with aliases" do
        let(:config) do
          <<~YAML
            default: &default
              pool_size: 2
              pool_timeout: 0.2

            development:
              <<: *default
              adapter: redis
              url: redis://localhost:6370
          YAML
        end

        it "correctly parses the config" do
          expect(Rage::PubSub::Adapters::Redis).to receive(:new).with({
            url: "redis://localhost:6370",
            pool_size: 2,
            pool_timeout: 0.2
          })

          subject
        end
      end

      context "with empty config" do
        let(:config) { "" }

        it "doesn't initialize the adapter" do
          expect(subject.adapter).to be_nil
        end
      end

      context "with missing env" do
        let(:config) do
          <<~YAML
            production:
              adapter: redis
              url: redis://localhost:6370
          YAML
        end

        it "doesn't initialize the adapter" do
          expect(subject.adapter).to be_nil
        end
      end
    end
  end

  describe "#code_loader" do
    subject { described_class.new.code_loader }

    describe "#reload_paths" do
      it "returns empty array by default" do
        expect(subject.reload_paths).to eq([])
      end

      it "accepts an array of string paths" do
        subject.reload_paths = ["app/views/**/*.erb", "app/views/**/*.haml"]

        expect(subject.reload_paths).to eq([
          Pathname.new("app/views/**/*.erb"),
          Pathname.new("app/views/**/*.haml")
        ])
      end

      it "accepts an array of Pathname objects" do
        paths = [Pathname.new("app/views/**/*.erb"), Pathname.new("app/views/**/*.haml")]
        subject.reload_paths = paths

        expect(subject.reload_paths).to eq(paths)
      end

      it "accepts a single string path" do
        subject.reload_paths = "app/views/**/*.erb"

        expect(subject.reload_paths).to eq([Pathname.new("app/views/**/*.erb")])
      end

      it "accepts a single Pathname object" do
        path = Pathname.new("app/views/**/*.erb")
        subject.reload_paths = path

        expect(subject.reload_paths).to eq([path])
      end

      it "accepts mixed string and Pathname objects" do
        pathname = Pathname.new("app/views/**/*.haml")
        subject.reload_paths = ["app/views/**/*.erb", pathname]

        expect(subject.reload_paths).to eq([
          Pathname.new("app/views/**/*.erb"),
          pathname
        ])
      end
    end
  end

  describe "#cable" do
    describe "#middlewares" do
      let(:config) { described_class.new }
      subject { config.cable }

      before do
        allow(Rage).to receive(:config).and_return(config)
      end

      context "with default settings" do
        it "includes OriginValidator with default allowed_request_origins" do
          middlewares = subject.middlewares

          expect(middlewares).to include([Rage::OriginValidator, [/localhost/], nil])
        end

        it "includes HTTP middleware excluding FiberWrapper" do
          config.middleware.use :test_middleware

          middlewares = subject.middlewares

          expect(middlewares).to include([:test_middleware, [], nil])
          expect(middlewares.flatten).not_to include(Rage::FiberWrapper)
        end
      end

      context "with custom allowed_request_origins" do
        it "includes OriginValidator with string origin" do
          subject.allowed_request_origins = "example.com"

          middlewares = subject.middlewares

          expect(middlewares).to include([Rage::OriginValidator, ["example.com"], nil])
        end

        it "includes OriginValidator with array of origins" do
          subject.allowed_request_origins = [/example\.com/, "myapp.com"]

          middlewares = subject.middlewares

          expect(middlewares).to include([Rage::OriginValidator, [/example\.com/, "myapp.com"], nil])
        end

        it "includes OriginValidator with nil wrapped in array" do
          subject.allowed_request_origins = nil

          middlewares = subject.middlewares

          expect(middlewares).to include([Rage::OriginValidator, [], nil])
        end
      end

      context "with disable_request_forgery_protection" do
        before do
          subject.disable_request_forgery_protection = true
        end

        it "excludes OriginValidator" do
          middlewares = subject.middlewares

          expect(middlewares.map(&:first)).not_to include(Rage::OriginValidator)
        end

        it "includes HTTP middleware" do
          config.middleware.use :test_middleware

          middlewares = subject.middlewares

          expect(middlewares).to include([:test_middleware, [], nil])
          expect(middlewares.flatten).not_to include(Rage::FiberWrapper)
        end
      end

      context "with include_http_middleware: true" do
        it "includes HTTP middleware" do
          config.middleware.use :first_middleware
          config.middleware.use :second_middleware

          middlewares = subject.middlewares(include_http_middleware: true)

          expect(middlewares).to include([:first_middleware, [], nil])
          expect(middlewares).to include([:second_middleware, [], nil])
        end

        it "excludes FiberWrapper from HTTP middleware" do
          middlewares = subject.middlewares(include_http_middleware: true)

          expect(middlewares.map(&:first)).not_to include(Rage::FiberWrapper)
        end
      end

      context "with include_http_middleware: false" do
        it "excludes HTTP middleware" do
          config.middleware.use :test_middleware

          middlewares = subject.middlewares(include_http_middleware: false)

          expect(middlewares.map(&:first)).not_to include(:test_middleware)
        end

        it "includes only cable-specific middleware" do
          middlewares = subject.middlewares(include_http_middleware: false)

          expect(middlewares).to eq([[Rage::OriginValidator, [/localhost/], nil]])
        end

        it "returns empty array when forgery protection is disabled" do
          subject.disable_request_forgery_protection = true

          middlewares = subject.middlewares(include_http_middleware: false)

          expect(middlewares).to eq([])
        end
      end

      context "with combined settings" do
        it "returns only HTTP middleware when forgery protection is disabled" do
          subject.disable_request_forgery_protection = true
          config.middleware.use :test_middleware

          middlewares = subject.middlewares

          expect(middlewares.map(&:first)).not_to include(Rage::OriginValidator)
          expect(middlewares).to include([:test_middleware, [], nil])
        end

        it "returns correct order with cable middleware first" do
          config.middleware.use :test_middleware

          middlewares = subject.middlewares

          origin_validator_index = middlewares.index { |m, _, _| m == Rage::OriginValidator }
          test_middleware_index = middlewares.index { |m, _, _| m == :test_middleware }

          expect(origin_validator_index).to be < test_middleware_index
        end
      end
    end
  end

  describe "#daemons" do
    subject { described_class.new.daemons }

    let(:daemon) { Class.new(Rage::Daemon) }

    it "returns empty list" do
      expect(subject.klasses).to be_empty
    end

    it "allows to add a daemon" do
      subject << daemon
      expect(subject.klasses).to eq([daemon])
    end

    context "with a daemon instance" do
      it "raises an error" do
        expect {
          subject << daemon.new
        }.to raise_error(/should inherit `Rage::Daemon`/)

        expect(subject.klasses).to be_empty
      end
    end

    context "with an incorrect class" do
      let(:daemon) { Class.new }

      it "raises an error" do
        expect {
          subject << daemon
        }.to raise_error(/should inherit `Rage::Daemon`/)

        expect(subject.klasses).to be_empty
      end
    end

    context "with a duplicate daemon" do
      it "raises an error" do
        subject << daemon

        expect {
          subject << daemon
        }.to raise_error(ArgumentError, /is already registered/)

        expect(subject.klasses).to eq([daemon])
      end
    end
  end
end
