# frozen_string_literal: true

require "tmpdir"
require "fileutils"

require_relative "../../lib/kubernetes_template_rendering/template_directory_renderer"
require_relative "../../lib/kubernetes_template_rendering/cli_arguments"
require_relative "../../lib/kubernetes_template_rendering/placeholder_expander"

# CI containers often have no UTF-8 locale (LANG/LC_ALL unset or "C"), which makes Ruby's
# Encoding.default_external US-ASCII. Templates containing non-ASCII characters such as an
# em dash must still render, independent of the locale.
RSpec.describe "UTF-8 handling independent of the locale" do
  let(:fixture_directory)  { File.expand_path("../fixtures/utf8/templates/app", __dir__) }
  let(:rendered_directory) { Dir.mktmpdir }
  let(:args)               { KubernetesTemplateRendering::CLIArguments.new(rendered_directory, fixture_directory, false, "") }
  let(:output_directory)   { File.join(rendered_directory, "us-east-1", "app", "orange") }

  around do |example|
    original_external = Encoding.default_external
    original_internal = Encoding.default_internal
    Encoding.default_external = Encoding::US_ASCII
    Encoding.default_internal = nil
    example.run
  ensure
    Encoding.default_external = original_external
    Encoding.default_internal = original_internal
  end

  after { FileUtils.rm_rf(rendered_directory) }

  def read_output(name)
    File.read(File.join(output_directory, name), encoding: "UTF-8")
  end

  describe "rendering a template directory containing non-ASCII characters" do
    before do
      stub_puts(KubernetesTemplateRendering::TemplateDirectoryRenderer)
      stub_puts(KubernetesTemplateRendering::ResourceSet)
      stub_puts(KubernetesTemplateRendering::Resource)

      KubernetesTemplateRendering::TemplateDirectoryRenderer
        .new(directories: [fixture_directory], rendered_directory: rendered_directory)
        .render(args)
    end

    it "renders a yaml.erb template with em dashes in text, Ruby code, variables and snippets" do
      output = read_output("app-cm.yaml")

      expect(output).to include("description: Rate limit — per minute")
      expect(output).to include("from-code: code — dash")
      expect(output).to include("from-variable: team—a")
      expect(output).to include("snippet: snippet — text")
      expect(output).to be_valid_encoding
    end

    it "renders a jsonnet template with em dashes" do
      output = read_output("app-deploy.yaml")

      expect(output).to include("description: Rate limit — per minute")
      expect(output).to be_valid_encoding
    end
  end

  describe KubernetesTemplateRendering::JsonnetTemplate do
    let(:template_path) { File.join(fixture_directory, "app-deploy.jsonnet") }

    it "hands UTF-8 tagged JSON to the JSON parser" do
      expect(JSON).to receive(:parse).and_wrap_original do |original, source, *rest|
        expect(source.encoding).to eq(Encoding::UTF_8)
        expect(source).to be_valid_encoding
        original.call(source, *rest)
      end

      described_class.render(template_path, {})
    end
  end

  describe KubernetesTemplateRendering::PlaceholderExpander do
    it "copies files containing non-ASCII characters without corrupting them" do
      source = File.join(rendered_directory, "SPP-PLACEHOLDER")
      FileUtils.mkdir_p(source)
      File.write(File.join(source, "config.yaml"), "namespace: SPP-PLACEHOLDER # rate — limit\n", encoding: "UTF-8")

      described_class.expand!(source_directory: source, target_name: "staging-qa02a", placeholder_token: "SPP-PLACEHOLDER")

      expanded = File.read(File.join(rendered_directory, "staging-qa02a", "config.yaml"), encoding: "UTF-8")
      expect(expanded).to eq("namespace: staging-qa02a # rate — limit\n")
    end
  end
end
