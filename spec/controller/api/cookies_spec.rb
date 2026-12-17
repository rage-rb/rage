# frozen_string_literal: true

require "rbnacl"
require "domain_name"

RSpec.describe Rage::Cookies do
  describe ".parse_cookie_header" do
    it "returns an empty hash when the header is missing" do
      expect(described_class.parse_cookie_header(nil)).to eq({})
    end

    it "parses and unescapes cookie values" do
      header = "user_id=123; callback_url=https%3A%2F%2Fexample.com"

      expect(described_class.parse_cookie_header(header)).to eq({
        user_id: "123",
        callback_url: "https://example.com"
      })
    end

    it "uses the first value when a cookie name appears more than once" do
      expect(described_class.parse_cookie_header("user_id=123; user_id=456")).to eq({ user_id: "123" })
    end
  end
end

RSpec.describe RageController::API do
  subject do
    cookie_header = cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
    described_class.new({ "HTTP_COOKIE" => cookie_header, **request_env }, nil)
  end

  let(:request_host) { "cookie.test.com" }
  let(:request_env) { { "HTTP_HOST" => request_host } }

  context "with a custom cookie reader" do
    let(:cookies) { { header_cookie: "header-value" } }
    let(:reader) { instance_spy(Proc) }

    before do
      allow(Rage.config).to receive(:cookie_reader).and_return(reader)
    end

    it "calls the reader lazily with the Rack environment" do
      cookie_jar = subject.cookies
      expect(reader).not_to have_received(:call)

      expect(reader).to receive(:call).once.with(subject.__env).and_return({ custom_cookie: "custom-value" })

      expect(cookie_jar[:custom_cookie]).to eq("custom-value")
      expect(cookie_jar[:header_cookie]).to be_nil
      expect(cookie_jar.size).to eq(1)
    end

    it "falls back to the HTTP_COOKIE header when the reader returns nil" do
      allow(reader).to receive(:call).and_return(nil)

      expect(subject.cookies[:header_cookie]).to eq("header-value")
    end

    it "preserves writes and deletions made before cookies are loaded" do
      allow(reader).to receive(:call).and_return({ user_id: "old", discarded: "old", reader_cookie: "value" })

      subject.cookies[:user_id] = "new"
      subject.cookies.delete(:discarded)

      expect(subject.cookies[:user_id]).to eq("new")
      expect(subject.cookies[:discarded]).to be_nil
      expect(subject.cookies[:reader_cookie]).to eq("value")
    end

    it "keeps cookie state shared with derived jars after loading" do
      allow(reader).to receive(:call).and_return({ reader_cookie: "value" })
      permanent_cookies = subject.cookies.permanent

      expect(permanent_cookies[:reader_cookie]).to eq("value")
      permanent_cookies[:new_cookie] = "new-value"

      expect(subject.cookies[:new_cookie]).to eq("new-value")
    end
  end

  context "with RbNaCl not loaded" do
    let(:cookies) { {} }

    it "fails with the correct error message" do
      hide_const("RbNaCl")

      expect {
        subject.cookies.encrypted[:session] = "encrypted"
      }.to raise_error(/Ensure the following line is added to your Gemfile/)

      expect {
        subject.cookies.signed[:session] = "signed"
      }.to raise_error(/Ensure the following line is added to your Gemfile/)
    end
  end

  context "with no cookies" do
    let(:cookies) { {} }

    it "works correctly" do
      expect(subject.cookies.size).to eq(0)
      expect(subject.cookies[:test_key]).to be_nil
      expect(subject.cookies.encrypted[:encrypted_test_key]).to be_nil
      expect(subject.cookies.signed[:signed_test_key]).to be_nil
    end
  end

  context "with cookies" do
    before do
      allow(Rage.config).to receive(:secret_key_base).and_return("b7ef8f0824ffbddb85818fb6898546a1")
      allow(Rage.config).to receive(:fallback_secret_key_base).and_return(%w(707ae8b7c9655bd5cd30fd407d2791e4))
    end

    let(:cookies) do
      {
        user_id: 112,
        callback_url: "https://test-host.com",
        session: "MDAAeSoXJxjazIR1ER55uE2KYYT5Bwabdws3Mu_SSgt563O6VE9dGGoSYjTQ_ShcJKWmymNAQpFG-Mg5",
        signed_session: "00.cHJpbWFyeS10ZXN0LXZhbHVl.ZZ-sxOrS0hyHXX4pcO5JkklmYuOwqU1C8EST4SW2_pM="
      }
    end

    it "correctly deserializes cookies" do
      expect(subject.cookies.size).to eq(4)
      expect(subject.cookies[:user_id]).to eq("112")
      expect(subject.cookies[:callback_url]).to eq("https://test-host.com")
      expect(subject.cookies.encrypted[:session]).to eq("primary-test-value")
      expect(subject.cookies.signed[:signed_session]).to eq("primary-test-value")
    end

    it "correctly updates local state" do
      subject.cookies[:user_id] = 555
      expect(subject.cookies.size).to eq(4)

      subject.cookies.delete(:callback_url)
      expect(subject.cookies.size).to eq(3)

      subject.cookies[:account_id] = 77
      expect(subject.cookies.size).to eq(4)

      subject.cookies.encrypted[:auth] = "test"
      expect(subject.cookies.size).to eq(5)

      subject.cookies.signed[:signed_auth] = "test"
      expect(subject.cookies.size).to eq(6)

      subject.cookies.signed[:empty] = ""
      expect(subject.cookies.signed[:empty]).to eq("")

      expect(subject.cookies[:user_id]).to eq("555")
      expect(subject.cookies[:callback_url]).to be_nil
      expect(subject.cookies[:account_id]).to eq("77")

      expect(subject.cookies[:auth]).not_to be_empty
      expect(subject.cookies[:auth]).not_to eq("test")
      expect(subject.cookies.encrypted[:auth]).to eq("test")

      expect(subject.cookies[:signed_auth]).to match(/\S+\.[A-Za-z0-9\-_]+=*/)
      expect(subject.cookies[:signed_auth]).not_to eq("test")
      expect(subject.cookies[:signed_auth]).to start_with("00.")
      expect(subject.cookies.signed[:signed_auth]).to eq("test")
    end

    it "correctly updates local state" do
      subject.cookies.delete(:user_id)

      expect(subject.cookies.size).to eq(3)
      expect(subject.cookies[:user_id]).to be_nil
    end

    context "with data encrypted with rotated key" do
      let(:cookies) do
        { session: "MDBDgi9VGfN221gVpLfGx3Hs_IwW5cdjxAd7U-uBFSwxYthYMY32WjTW_C3e70rZthg1R936g8Jhwe59wg==" }
      end

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "correctly decrypts data" do
        expect(subject.cookies.encrypted[:session]).to eq("fallback-test-value")
      end
    end

    context "with data signed with rotated key" do
      let(:cookies) do
        { signed_session: "00.ZmFsbGJhY2stdGVzdC12YWx1ZQ==.gwkZRj1U44ZJF1DTp8hD5g6mVuV__VlhO-_hQmFFh2o=" }
      end

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "correctly verifies data" do
        expect(subject.cookies.signed[:signed_session]).to eq("fallback-test-value")
      end
    end

    context "with legacy key" do
      let(:cookies) do
        { session: "MDDPbSUSGqXtww1LMHHcCSiYFE_EMswmzJRbs0koNSFUz9CHbHR-wAwv7vDj5MJFom_7XGwB-FNW5M8P-0K4uw==" }
      end

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "correctly decrypts data" do
        expect(subject.cookies.encrypted[:session]).to eq("primary-old-test-value")
      end
    end

    context "with incorrectly encrypted data" do
      let(:cookies) { { session: "MDBDgi9VGfN221gVpLfGx3Hs" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.encrypted[:session]).to be_nil
      end
    end

    context "with incorrectly signed data" do
      let(:cookies) { { signed_session: "00.cHJpbWFyeS10ZXN0LXZhbHVl.AZ-sxOrS0hyHXX4pcO5JkklmYuOwqU1C8EST4SW2_pM=" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.signed[:signed_session]).to be_nil
      end
    end

    context "with malformed signed data" do
      let(:cookies) { { signed_session: "invalid-format" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.signed[:signed_session]).to be_nil
      end
    end

    context "with signed data without version" do
      let(:cookies) { { signed_session: "cHJpbWFyeS10ZXN0LXZhbHVl.QvfwLAsdvVmqksjeNFaQVWmKIloxKUFqN-tHWdrxY4E=" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.signed[:signed_session]).to be_nil
      end
    end

    context "with unsupported signed version" do
      let(:cookies) { { signed_session: "01.cHJpbWFyeS10ZXN0LXZhbHVl.QvfwLAsdvVmqksjeNFaQVWmKIloxKUFqN-tHWdrxY4E=" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.signed[:signed_session]).to be_nil
      end
    end

    context "with incorrectly base64 encoded data" do
      let(:cookies) { { session: ";;;;;;;" } }

      before do
        allow(Rage).to receive(:logger).and_return(double(debug: nil))
      end

      it "return nil" do
        expect(subject.cookies.encrypted[:session]).to be_nil
      end
    end

    context "with decoded data" do
      let(:cookies) { { data: "---%0A%3Aaccount_id%3A+10%0A" } }

      it "correctly decodes data" do
        expect(subject.cookies[:data]).to eq("---\n:account_id: 10\n")
      end
    end
  end

  context "when setting cookies" do
    let(:cookies) { [] }
    let(:response_cookies) do
      subject.headers.each_with_object({}) do |(header, value), memo|
        if header.downcase == "set-cookie"
          cookie_values = if Gem::Version.new(Rack.release) < Gem::Version.new(3)
            value.split("\n")
          else
            Array(value)
          end

          cookie_values.each do |cookie|
            k, v = cookie.split("=", 2)
            memo[k.to_sym] = v
          end
        end
      end
    end

    it "sets scalar values with a root path by default" do
      subject.cookies[:user_id] = 100

      expect(response_cookies.size).to eq(1)
      expect(response_cookies[:user_id]).to eq("100; path=/")
    end

    it "sets hash values with a root path by default" do
      subject.cookies[:user_id] = { value: 100 }
      expect(response_cookies[:user_id]).to eq("100; path=/")
    end

    it "uses the default path when a hash value provides a nil path" do
      subject.cookies[:user_id] = { value: 100, path: nil }
      expect(response_cookies[:user_id]).to eq("100; path=/")
    end

    it "allows hash values to override the default path" do
      subject.cookies[:user_id] = {
        path: "/users",
        secure: true,
        httponly: true,
        same_site: :lax,
        value: 110
      }

      expect(response_cookies[:user_id].downcase).to eq("110; path=/users; secure; httponly; samesite=lax")
    end

    it "correctly sets multiple values" do
      subject.cookies[:user_id] = 1
      subject.cookies[:account_id] = 2
      subject.cookies[:session_id] = 3

      expect(response_cookies.size).to eq(3)
      expect(response_cookies[:user_id]).to eq("1; path=/")
      expect(response_cookies[:account_id]).to eq("2; path=/")
      expect(response_cookies[:session_id]).to eq("3; path=/")
    end

    it "escapes data" do
      subject.cookies[:data] = { user_id: 1, account_id: "2" }.to_json
      expect(response_cookies[:data]).to eq("%7B%22user_id%22%3A1%2C%22account_id%22%3A%222%22%7D; path=/")
    end

    it "reuses the same Set-Cookie key" do
      subject.cookies[:user_id] = 100
      subject.cookies.delete(:user_id)
      subject.cookies[:user_id] = 200

      expect(subject.headers.count { |k, _| k.downcase == "set-cookie" }).to eq(1)
    end

    context "with string domain" do
      it "correctly sets domain value" do
        subject.cookies[:user_id] = {
          domain: "test.com",
          value: 120
        }

        expect(response_cookies[:user_id]).to eq("120; domain=test.com; path=/")
      end
    end

    context "with array domain" do
      it "correctly sets domain value" do
        subject.cookies[:user_id] = {
          domain: %w(api.test.com cookie.test.com),
          value: 120
        }

        expect(response_cookies[:user_id]).to eq("120; domain=cookie.test.com; path=/")
      end

      context "when request host includes a port" do
        let(:request_host) { "cookie.test.com:3000" }

        it "correctly sets domain value" do
          subject.cookies[:user_id] = {
            domain: %w(api.test.com cookie.test.com),
            value: 120
          }

          expect(response_cookies[:user_id]).to eq("120; domain=cookie.test.com; path=/")
        end
      end

      context "when request host uses different casing" do
        let(:request_host) { "COOKIE.TEST.COM" }

        it "correctly sets domain value" do
          subject.cookies[:user_id] = {
            domain: %w(api.test.com cookie.test.com),
            value: 120
          }

          expect(response_cookies[:user_id]).to eq("120; domain=cookie.test.com; path=/")
        end
      end

      context "when request host uses different casing and includes a port" do
        let(:request_host) { "COOKIE.TEST.COM:3000" }

        it "correctly sets domain value" do
          subject.cookies[:user_id] = {
            domain: %w(api.test.com cookie.test.com),
            value: 120
          }

          expect(response_cookies[:user_id]).to eq("120; domain=cookie.test.com; path=/")
        end
      end

      context "when request uses SERVER_NAME fallback" do
        let(:request_env) do
          {
            "SERVER_NAME" => "cookie.test.com",
            "SERVER_PORT" => "3000"
          }
        end

        it "correctly sets domain value" do
          subject.cookies[:user_id] = {
            domain: %w(api.test.com cookie.test.com),
            value: 120
          }

          expect(response_cookies[:user_id]).to eq("120; domain=cookie.test.com; path=/")
        end
      end
    end

    context "with :all domain" do
      it "correctly sets domain value" do
        subject.cookies[:user_id] = {
          domain: :all,
          value: 120
        }

        expect(response_cookies[:user_id]).to eq("120; domain=test.com; path=/")
      end

      context "when request uses SERVER_NAME fallback" do
        let(:request_env) do
          {
            "SERVER_NAME" => "cookie.test.com",
            "SERVER_PORT" => "3000"
          }
        end

        it "correctly sets domain value" do
          subject.cookies[:user_id] = {
            domain: :all,
            value: 120
          }

          expect(response_cookies[:user_id]).to eq("120; domain=test.com; path=/")
        end
      end
    end

    context "with permanent cookies" do
      it "correctly sets permanent cookies" do
        subject.cookies.permanent[:user_id] = 333
        expect(response_cookies[:user_id]).to match(/333; path=\/; expires=\w{3}, \d{2} \w{3} #{Time.now.year + 20} \d{2}:\d{2}:\d{2} GMT/)
      end

      it "correctly sets permanent cookies with hash values" do
        subject.cookies.permanent[:user_id] = { value: 444 }
        expect(response_cookies[:user_id]).to match(/444; path=\/; expires=\w{3}, \d{2} \w{3} #{Time.now.year + 20} \d{2}:\d{2}:\d{2} GMT/)
      end

      it "correctly sets permanent cookies with encrypted values" do
        allow(Rage.config).to receive(:secret_key_base).and_return("b7ef8f0824ffbddb85818fb6898546a1")

        subject.cookies.encrypted.permanent[:user_id] = "secret"
        expect(response_cookies[:user_id]).to match(/\S+; path=\/; expires=\w{3}, \d{2} \w{3} #{Time.now.year + 20} \d{2}:\d{2}:\d{2} GMT/)
      end

      it "correctly sets permanent cookies with signed values" do
        allow(Rage.config).to receive(:secret_key_base).and_return("b7ef8f0824ffbddb85818fb6898546a1")

        subject.cookies.signed.permanent[:user_id] = "secret"
        expect(response_cookies[:user_id]).to match(/00\.\S+\.\S+; path=\/; expires=\w{3}, \d{2} \w{3} #{Time.now.year + 20} \d{2}:\d{2}:\d{2} GMT/)
      end

      it "doesn't override expiration date" do
        subject.cookies.permanent[:user_id] = { value: 444, expires: Time.now }
        expect(response_cookies[:user_id]).to match(/444; path=\/; expires=\w{3}, \d{2} \w{3} #{Time.now.year} \d{2}:\d{2}:\d{2} GMT/)
      end

      it "resets expiration flag" do
        subject.cookies.permanent[:user_id] = 555
        subject.cookies[:account_id] = 2

        expect(response_cookies[:account_id]).to eq("2; path=/")
      end
    end
  end
end
