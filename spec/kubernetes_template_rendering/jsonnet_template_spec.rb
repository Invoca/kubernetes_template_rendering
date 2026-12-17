# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "yaml"

require_relative "../../lib/kubernetes_template_rendering/jsonnet_template"

RSpec.describe KubernetesTemplateRendering::JsonnetTemplate do
  around do |example|
    original_engine = ENV.fetch("KTR_JSONNET_ENGINE", nil)
    original_path = ENV.fetch("PATH", nil)
    ENV.delete("KTR_JSONNET_ENGINE")
    described_class.reset_go_jsonnet_detection!
    example.run
  ensure
    original_engine.nil? ? ENV.delete("KTR_JSONNET_ENGINE") : ENV["KTR_JSONNET_ENGINE"] = original_engine
    ENV["PATH"] = original_path
    described_class.reset_go_jsonnet_detection!
  end

  let(:namespace_fixture) { File.expand_path("../fixtures/resource_set/app-namespace.jsonnet", __dir__) }
  let(:namespace_vars)    { { "owner" => "omega", "namespace" => "call-imports" } }

  def with_fake_jsonnet_on_path(script_body)
    Dir.mktmpdir do |bin_dir|
      fake_bin = File.join(bin_dir, "jsonnet")
      File.write(fake_bin, script_body)
      File.chmod(0o755, fake_bin)
      ENV["PATH"] = bin_dir
      described_class.reset_go_jsonnet_detection!
      yield bin_dir
    end
  end

  def with_empty_path
    Dir.mktmpdir do |empty_dir|
      ENV["PATH"] = empty_dir
      described_class.reset_go_jsonnet_detection!
      yield empty_dir
    end
  end

  describe ".resolve_engine" do
    it "defaults to cpp when neither explicit option nor KTR_JSONNET_ENGINE is set" do
      expect(described_class.resolve_engine).to eq("cpp")
    end

    it "defaults to cpp when KTR_JSONNET_ENGINE is empty" do
      ENV["KTR_JSONNET_ENGINE"] = ""
      expect(described_class.resolve_engine).to eq("cpp")
    end

    it "reads KTR_JSONNET_ENGINE when no explicit engine is passed" do
      ENV["KTR_JSONNET_ENGINE"] = "go"
      expect(described_class.resolve_engine).to eq("go")

      ENV["KTR_JSONNET_ENGINE"] = "auto"
      expect(described_class.resolve_engine).to eq("auto")
    end

    it "gives explicit engine precedence over KTR_JSONNET_ENGINE" do
      ENV["KTR_JSONNET_ENGINE"] = "go"
      expect(described_class.resolve_engine("cpp")).to eq("cpp")
      expect(described_class.resolve_engine(:auto)).to eq("auto")
    end

    it "raises ArgumentError for an invalid explicit engine" do
      expect { described_class.resolve_engine("rust") }
        .to raise_error(ArgumentError, /Invalid jsonnet_engine "rust".*cpp, go, auto/)
      expect { described_class.resolve_engine("") }
        .to raise_error(ArgumentError, /Invalid jsonnet_engine ""/)
    end

    it "raises ArgumentError for an invalid KTR_JSONNET_ENGINE value" do
      ENV["KTR_JSONNET_ENGINE"] = "bogus"
      expect { described_class.resolve_engine }
        .to raise_error(ArgumentError, /Invalid jsonnet_engine "bogus".*cpp, go, auto/)
    end
  end

  describe ".go_jsonnet_available? and detection caching" do
    it "returns true and caches the result when jsonnet --version reports Go implementation" do
      status = instance_double(Process::Status, success?: true)
      expect(Open3).to receive(:capture3).with("jsonnet", "--version").once.and_return(
        ["Jsonnet commandline interpreter (Go implementation) v0.22.0\n", "", status]
      )

      expect(described_class.go_jsonnet_available?).to be(true)
      expect(described_class.go_jsonnet_available?).to be(true)
    end

    it "returns false when jsonnet --version reports C++ implementation" do
      with_fake_jsonnet_on_path("#!/bin/sh\necho 'Jsonnet commandline interpreter v0.20.0'\n") do
        expect(described_class.go_jsonnet_available?).to be(false)
        expect(described_class.go_jsonnet_detection[:reason]).to include("not go-jsonnet")
      end
    end

    it "returns false when jsonnet is missing from PATH" do
      with_empty_path do
        expect(described_class.go_jsonnet_available?).to be(false)
        expect(described_class.go_jsonnet_detection[:reason]).to include("no executable `jsonnet` binary found on PATH")
      end
    end

    it "returns false when jsonnet --version exits non-zero" do
      with_fake_jsonnet_on_path("#!/bin/sh\necho 'boom' >&2\nexit 2\n") do
        expect(described_class.go_jsonnet_available?).to be(false)
        expect(described_class.go_jsonnet_detection[:reason]).to include("exited with status 2")
      end
    end
  end

  describe "auto mode fallback" do
    it "quietly falls back to the C++ gem when jsonnet is missing from PATH" do
      with_empty_path do
        expect(Jsonnet::VM).to receive(:new).and_call_original
        rendered = described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "auto")
        expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
      end
    end

    it "quietly falls back to the C++ gem when jsonnet on PATH is the C++ implementation" do
      with_fake_jsonnet_on_path("#!/bin/sh\necho 'Jsonnet commandline interpreter v0.20.0'\n") do
        expect(Jsonnet::VM).to receive(:new).and_call_original
        rendered = described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "auto")
        expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
      end
    end

    it "uses go-jsonnet when available on PATH" do
      skip "go-jsonnet binary not available on PATH" unless described_class.go_jsonnet_available?

      expect(Jsonnet::VM).not_to receive(:new)
      rendered = described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "auto")
      expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
    end
  end

  describe "go mode error handling" do
    it "raises GoJsonnetUnavailableError when jsonnet is missing from PATH" do
      with_empty_path do
        expect { described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "go") }
          .to raise_error(
            described_class::GoJsonnetUnavailableError,
            /go-jsonnet engine requested.*no executable `jsonnet` binary found on PATH.*--jsonnet-engine=cpp/
          )
      end
    end

    it "raises GoJsonnetUnavailableError when jsonnet on PATH is not go-jsonnet" do
      with_fake_jsonnet_on_path("#!/bin/sh\necho 'Jsonnet commandline interpreter v0.20.0'\n") do
        expect { described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "go") }
          .to raise_error(
            described_class::GoJsonnetUnavailableError,
            /go-jsonnet engine requested.*not go-jsonnet.*Jsonnet commandline interpreter v0\.20\.0/
          )
      end
    end

    it "raises Jsonnet::EvaluationError including stderr on syntax error and cleans up temp vars file" do
      skip "go-jsonnet binary not available on PATH" unless described_class.go_jsonnet_available?

      captured_vars_path = nil
      allow(Open3).to receive(:capture3).and_wrap_original do |orig, *cmd|
        if (tla_idx = cmd.index("--tla-code-file"))
          captured_vars_path = cmd[tla_idx + 1].sub(/\Avars=/, "")
        end
        orig.call(*cmd)
      end

      Dir.mktmpdir do |dir|
        bad_template = File.join(dir, "broken.jsonnet")
        File.write(bad_template, "function(vars) { broken: +++ }\n")

        expect { described_class.render(bad_template, namespace_vars, jsonnet_engine: "go") }
          .to raise_error(Jsonnet::EvaluationError, /STATIC ERROR|unexpected/i)
        expect(captured_vars_path).not_to be_nil
        expect(File.exist?(captured_vars_path)).to be(false)
      end
    end

    it "passes vars via --tla-code-file and removes the temp file after rendering" do
      skip "go-jsonnet binary not available on PATH" unless described_class.go_jsonnet_available?

      captured_vars_path = nil
      allow(Open3).to receive(:capture3).and_wrap_original do |orig, *cmd|
        if (tla_idx = cmd.index("--tla-code-file"))
          captured_vars_path = cmd[tla_idx + 1].sub(/\Avars=/, "")
        end
        orig.call(*cmd)
      end

      rendered = described_class.render(namespace_fixture, namespace_vars, jsonnet_engine: "go")
      expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
      expect(captured_vars_path).not_to be_nil
      expect(File.exist?(captured_vars_path)).to be(false)
    end
  end

  describe "cpp and go engine parity" do
    before do
      skip "go-jsonnet binary not available on PATH" unless described_class.go_jsonnet_available?
    end

    def parse_rendered(result)
      case result
      when Hash
        result.transform_values { |yaml| YAML.safe_load(yaml) }
      else
        YAML.safe_load(result)
      end
    end

    [
      [
        "single-file namespace fixture",
        File.expand_path("../fixtures/resource_set/app-namespace.jsonnet", __dir__),
        { "owner" => "omega", "namespace" => "call-imports" }
      ],
      [
        "flat multi-file fixture",
        File.expand_path("../fixtures/jsonnet/multi_file_example.jsonnet", __dir__),
        { "name" => "pnapi", "container_name" => "app", "container_sha" => "abcd1234" }
      ],
      [
        "nested multi-file fixture",
        File.expand_path("../fixtures/jsonnet/nested_multi_file_example.jsonnet", __dir__),
        { "name" => "pnapi", "container_name" => "app", "container_sha" => "abcd1234" }
      ],
      [
        "nested path multi-file fixture",
        File.expand_path("../fixtures/jsonnet/nested_path_multi_file_example.jsonnet", __dir__),
        { "name" => "pnapi" }
      ]
    ].each do |label, fixture_path, vars|
      it "produces identical parsed output for #{label}" do
        cpp_result = described_class.render(fixture_path, vars, jsonnet_engine: "cpp")
        go_result  = described_class.render(fixture_path, vars, jsonnet_engine: "go")

        expect(parse_rendered(go_result)).to eq(parse_rendered(cpp_result))
      end
    end

    it "produces identical parsed output for templates importing libraries via jsonnet_library_path" do
      Dir.mktmpdir do |dir|
        lib_dir = File.join(dir, "vendor")
        FileUtils.mkdir_p(lib_dir)
        File.write(
          File.join(lib_dir, "helpers.libsonnet"),
          "{ label(app):: { 'app.kubernetes.io/name': app, 'managed-by': 'ktr' } }\n"
        )

        template_path = File.join(dir, "service.jsonnet")
        File.write(template_path, <<~JSONNET)
          local helpers = import 'helpers.libsonnet';
          function(vars) {
            apiVersion: 'v1',
            kind: 'Service',
            metadata: {
              name: vars.name,
              labels: helpers.label(vars.name),
            },
          }
        JSONNET

        vars = { "name" => "voice-agent" }
        cpp_result = described_class.render(template_path, vars, jsonnet_library_path: lib_dir, jsonnet_engine: "cpp")
        go_result  = described_class.render(template_path, vars, jsonnet_library_path: lib_dir, jsonnet_engine: "go")

        expect(parse_rendered(go_result)).to eq(parse_rendered(cpp_result))
        expect(parse_rendered(go_result)["metadata"]["labels"]).to eq(
          "app.kubernetes.io/name" => "voice-agent",
          "managed-by" => "ktr"
        )
      end
    end

    it "handles large (~25 KB) vars TLA payloads identically via temp file" do
      Dir.mktmpdir do |dir|
        template_path = File.join(dir, "large_vars.jsonnet")
        File.write(template_path, <<~JSONNET)
          function(vars) {
            kind: 'ConfigMap',
            data: {
              count: std.length(vars.entries),
              first: vars.entries[0].key,
              last: vars.entries[std.length(vars.entries) - 1].value,
            },
          }
        JSONNET

        entries = 250.times.map { |i| { "key" => "k#{i}", "value" => "v#{i}-#{'x' * 80}" } }
        vars = { "entries" => entries }
        expect(vars.to_json.bytesize).to be > 20_000

        cpp_result = described_class.render(template_path, vars, jsonnet_engine: "cpp")
        go_result  = described_class.render(template_path, vars, jsonnet_engine: "go")

        expect(parse_rendered(go_result)).to eq(parse_rendered(cpp_result))
      end
    end

    it "respects KTR_JSONNET_ENGINE=go when no explicit jsonnet_engine is passed" do
      ENV["KTR_JSONNET_ENGINE"] = "go"
      expect(Jsonnet::VM).not_to receive(:new)

      rendered = described_class.render(namespace_fixture, namespace_vars)
      expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
    end

    it "supports passing jsonnet_engine to JsonnetTemplate.new" do
      expect(Jsonnet::VM).not_to receive(:new)

      template = described_class.new(namespace_fixture, namespace_vars, jsonnet_engine: "go")
      rendered = template.render
      expect(YAML.safe_load(rendered)["metadata"]["name"]).to eq("app-call-imports")
    end
  end
end
