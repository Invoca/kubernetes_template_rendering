# frozen_string_literal: true

require 'tmpdir'

require_relative "../../lib/kubernetes_template_rendering/cli"

RSpec.describe KubernetesTemplateRendering::CLI do
  subject(:cli) do
    described_class.send(:parse, options).first
  rescue SystemExit => ex
    if expect_system_exit
      raise
    else
      raise "Unexpected SystemExit: #{ex}"
    end
  end

  let(:render_option) { "--rendered-directory=#{render_directory}" }
  let(:templates_directory) { "/tmp/templates" }
  let(:template_directory_option) { File.join(templates_directory, "tts-service") }
  let(:help_option) { "--help" }
  let(:platform_name) { "staging-test" }
  let(:render_directory) { Dir.mktmpdir }
  let(:expect_system_exit) { false }

  before do
    stub_const("ARGV", options)
    allow(described_class).to receive(:puts)
    FileUtils.rm_rf(templates_directory)
    Dir.mkdir(templates_directory)
  end

  context "when neither required options is provided" do
    let(:expect_system_exit) { true }
    let(:options) { [] }

    it "exits" do
      expect(STDERR).to receive(:puts)
      expect { cli }.to raise_exception(SystemExit)
    end
  end

  context "when the help option is passed" do
    let(:expect_system_exit) { true }
    let(:options) { [help_option] }

    it "exits" do
      expect { cli }.to raise_exception(SystemExit)
    end
  end

  describe "multi-directory options" do
    let(:directories_with_definitions) { 3.times.map { |i| "dir#{i}" } }
    let(:no_definition_directories) { 2.times.map { |i| "empty#{i}" } }
    let(:expected_directories) { directories_with_definitions.map { |dir| File.join(templates_directory, dir) } }

    before do
      directories_with_definitions.each do |name|
        path = File.join(templates_directory, name)
        FileUtils.mkdir(path)
        FileUtils.touch(File.join(path, described_class::DEFINITIONS_FILENAME))
      end

      no_definition_directories.each do |name|
        path = File.join(templates_directory, name)
        FileUtils.mkdir(path)
      end
    end

    context "when the root templates folder is passed" do
      let(:options) { [render_option, templates_directory] }
      let(:expected_directories) { directories_with_definitions.map { |dir| File.join(templates_directory, dir) } }

      it "returns a configured TemplateDirectoryRenderer" do
        expect(cli).to be_a(KubernetesTemplateRendering::TemplateDirectoryRenderer)
        expect(cli.directories.sort).to eq(expected_directories.sort)
        expect(cli.rendered_directory).to eq(render_directory)
      end
    end
  end

  describe "--reconcile flag" do
    let(:options) { [render_option, "--reconcile", template_directory_option] }

    before do
      FileUtils.mkdir(template_directory_option) rescue nil
      FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
    end

    it "sets reconcile to true on the parsed args" do
      _renderer, args = described_class.send(:parse, options)
      expect(args.reconcile?).to be(true)
    end

    context "with --no-reconcile" do
      let(:options) { [render_option, "--no-reconcile", template_directory_option] }

      it "sets reconcile to false" do
        _renderer, args = described_class.send(:parse, options)
        expect(args.reconcile?).to be(false)
      end
    end

    context "when omitted" do
      let(:options) { [render_option, template_directory_option] }

      it "defaults reconcile to false" do
        _renderer, args = described_class.send(:parse, options)
        expect(args.reconcile?).to be(false)
      end
    end

    context "when combined with --prune" do
      let(:expect_system_exit) { true }
      let(:options) { [render_option, "--reconcile", "--prune", template_directory_option] }

      it "exits with a mutually-exclusive error" do
        expect(STDERR).to receive(:puts).with(/--reconcile and --prune are mutually exclusive/)
        expect { described_class.send(:parse, options) }.to raise_exception(SystemExit)
      end
    end

    context "when combined with --only" do
      let(:expect_system_exit) { true }
      let(:options) { [render_option, "--reconcile", "--only=frontend", template_directory_option] }

      it "exits with a mutually-exclusive error" do
        expect(STDERR).to receive(:puts).with(/--reconcile and --only are mutually exclusive/)
        expect { described_class.send(:parse, options) }.to raise_exception(SystemExit)
      end
    end
  end

  context "when a template directory name is passed" do
    let(:options) { [render_option, template_directory_option] }

    context "and directory exists" do
      before do
        FileUtils.mkdir(template_directory_option) rescue nil
        FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
      end

      it "returns a configured TemplateDirectoryRenderer" do
        renderer = instance_double(KubernetesTemplateRendering::TemplateDirectoryRenderer)
        expect(KubernetesTemplateRendering::TemplateDirectoryRenderer).to receive(:new)
                                               .with(
                                                 directories: [template_directory_option],
                                                 rendered_directory: render_directory,
                                                 color: nil,
                                                 region: nil,
                                                 cluster_type: nil,
                                                 variable_overrides: nil,
                                                 source_repo: nil,
                                                 spps: [],
                                                 only: [],
                                                 jsonnet_engine: nil
                                               )
                                               .and_return(renderer)

        expect(cli).to eq(renderer)
      end
    end

    context "and directory doesn't exist" do
      before do
        FileUtils.rm_rf(template_directory_option)
      end

      it "raises an exception" do
        expect{ cli }.to raise_exception(ArgumentError, /template directory not found/)
      end
    end
  end

  describe "--spp flag" do
    let(:options) { [render_option, "--spp=staging-qa02a", "--spp=staging-qa08a", "--spp=staging-qa02a", template_directory_option] }

    before do
      FileUtils.mkdir_p(template_directory_option)
      FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
    end

    it "accumulates SPP names and deduplicates" do
      _, args = described_class.send(:parse, options)
      expect(args.spps).to eq(["staging-qa02a", "staging-qa08a"])
    end

    it "threads the SPP targets into the renderer" do
      expect(cli.spps).to eq(["staging-qa02a", "staging-qa08a"])
    end

    it "defaults to an empty list when not provided" do
      _, args = described_class.send(:parse, [render_option, template_directory_option])
      expect(args.spps).to eq([])
    end
  end

  describe "--only flag" do
    let(:options) { [render_option, template_directory_option] }

    before do
      FileUtils.mkdir_p(template_directory_option)
      FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
    end

    it "accumulates entry names and deduplicates" do
      _, args = described_class.send(:parse, [render_option, "--only=staging", "--only=staging.test", "--only=staging", template_directory_option])
      expect(args.only).to eq(["staging", "staging.test"])
    end

    it "defaults to an empty list when not provided" do
      _, args = described_class.send(:parse, [render_option, template_directory_option])
      expect(args.only).to eq([])
    end
  end

  describe "--variable-override parsing" do
    # required by the file-wide before-hook, which consumes `options`; copied from the --only block's let
    let(:options) { [render_option, template_directory_option] }

    before do
      FileUtils.mkdir_p(template_directory_option)
      FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
    end

    it "keeps legacy top-level string overrides unchanged, including comma-splitting" do
      _, args = described_class.send(:parse, [render_option, "--variable-override=deploySha:abc123,rails_env:staging", template_directory_option])
      expect(args.variable_overrides).to eq("deploySha" => "abc123", "rails_env" => "staging")
    end

    it "deep-merges dotted-path and JSON overrides in command-line order" do
      options = [
        render_option,
        "--variable-override=deploySha:abc123",
        '--variable-override-json={"components":{"webServer":{"hpa":{"minReplicas":1,"maxReplicas":4}}}}',
        "--variable-override=components.webServer.hpa.minReplicas:2",
        template_directory_option
      ]
      _, args = described_class.send(:parse, options)
      expect(args.variable_overrides).to eq(
        "deploySha"  => "abc123",
        "components" => { "webServer" => { "hpa" => { "minReplicas" => 2, "maxReplicas" => 4 } } }
      )
    end

    it "echoes the parsed overrides to stdout" do
      expect(described_class).to receive(:puts).with(/\AVariable overrides \(deep-merged after definitions\.yaml\): /)
      described_class.send(:parse, [render_option, "--variable-override=deploySha:abc", template_directory_option])
    end

    it "exits 1 with a STDERR message for invalid --variable-override-json" do
      expect(STDERR).to receive(:puts).with(/not valid JSON/)
      expect { described_class.send(:parse, [render_option, "--variable-override-json={nope", template_directory_option]) }
        .to raise_exception(SystemExit)
    end

    it "exits 1 with a STDERR message for an empty dotted-path segment" do
      expect(STDERR).to receive(:puts).with(/empty path segment/)
      expect { described_class.send(:parse, [render_option, "--variable-override=a..b:1", template_directory_option]) }
        .to raise_exception(SystemExit)
    end
  end

  describe "--jsonnet-engine flag" do
    let(:options) { [render_option, template_directory_option] }

    before do
      FileUtils.mkdir_p(template_directory_option)
      FileUtils.touch(File.join(template_directory_option, described_class::DEFINITIONS_FILENAME))
    end

    around do |example|
      original = ENV.fetch("KTR_JSONNET_ENGINE", nil)
      ENV.delete("KTR_JSONNET_ENGINE")
      example.run
    ensure
      original.nil? ? ENV.delete("KTR_JSONNET_ENGINE") : ENV["KTR_JSONNET_ENGINE"] = original
    end

    it "defaults jsonnet_engine to nil on args and renderer when not provided" do
      renderer, args = described_class.send(:parse, [render_option, template_directory_option])
      expect(args.jsonnet_engine).to be_nil
      expect(renderer.jsonnet_engine).to be_nil
    end

    it "parses --jsonnet-engine and passes it to args and renderer" do
      renderer, args = described_class.send(:parse, [render_option, "--jsonnet-engine=go", template_directory_option])
      expect(args.jsonnet_engine).to eq("go")
      expect(renderer.jsonnet_engine).to eq("go")
    end

    it "lets --jsonnet-engine override KTR_JSONNET_ENGINE" do
      ENV["KTR_JSONNET_ENGINE"] = "invalid"
      renderer, args = described_class.send(:parse, [render_option, "--jsonnet-engine=cpp", template_directory_option])
      expect(args.jsonnet_engine).to eq("cpp")
      expect(renderer.jsonnet_engine).to eq("cpp")
    end

    it "exits 1 with a STDERR message for an invalid --jsonnet-engine value" do
      expect(STDERR).to receive(:puts).with(/Invalid jsonnet_engine/)
      expect { described_class.send(:parse, [render_option, "--jsonnet-engine=rust", template_directory_option]) }
        .to raise_exception(SystemExit)
    end

    it "exits 1 with a STDERR message for an invalid KTR_JSONNET_ENGINE value" do
      ENV["KTR_JSONNET_ENGINE"] = "rust"
      expect(STDERR).to receive(:puts).with(/Invalid jsonnet_engine/)
      expect { described_class.send(:parse, [render_option, template_directory_option]) }
        .to raise_exception(SystemExit)
    end
  end
end
