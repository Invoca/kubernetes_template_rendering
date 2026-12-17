# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

require_relative "../../lib/kubernetes_template_rendering/jsonnet_template"

RSpec.describe "exe/render_templates" do
  let(:exe) { File.expand_path("../../exe/render_templates", __dir__) }

  it "renders UTF-8 template content under a US-ASCII locale" do
    Dir.mktmpdir do |dir|
      templates = File.join(dir, "templates")
      rendered = File.join(dir, "rendered")
      FileUtils.mkdir_p(templates)
      File.write(File.join(templates, "app-cm.jsonnet"), %({ kind: "ConfigMap", data: { summary: "a — b" } }\n))
      File.write(File.join(templates, "definitions.yaml"), {
        "prod" => { "directory" => "%{plain_region}/%{type}/%{color}/app", "regions" => ["us-east-1"], "colors" => ["orange"], "variables" => {} }
      }.to_yaml)

      _, stderr, status = Open3.capture3({ "LANG" => "C", "LC_ALL" => "C" }, RbConfig.ruby, exe, "--no-fork", "--rendered-directory=#{rendered}", templates)

      expect(status).to be_success, stderr
      output = File.read(File.join(rendered, "us-east-1/prod/orange/app/app-cm.yaml"), encoding: Encoding::UTF_8)
      expect(YAML.safe_load(output)).to eq("kind" => "ConfigMap", "data" => { "summary" => "a — b" })
    end
  end

  it "renders UTF-8 template content with --jsonnet-engine=go under a US-ASCII locale" do
    skip "go-jsonnet binary not available on PATH" unless KubernetesTemplateRendering::JsonnetTemplate.go_jsonnet_available?

    Dir.mktmpdir do |dir|
      templates = File.join(dir, "templates")
      rendered = File.join(dir, "rendered")
      FileUtils.mkdir_p(templates)
      File.write(File.join(templates, "app-cm.jsonnet"), %({ kind: "ConfigMap", data: { summary: "a — b" } }\n))
      File.write(File.join(templates, "definitions.yaml"), {
        "prod" => { "directory" => "%{plain_region}/%{type}/%{color}/app", "regions" => ["us-east-1"], "colors" => ["orange"], "variables" => {} }
      }.to_yaml)

      _, stderr, status = Open3.capture3(
        { "LANG" => "C", "LC_ALL" => "C" },
        RbConfig.ruby, exe, "--no-fork", "--jsonnet-engine=go", "--rendered-directory=#{rendered}", templates
      )

      expect(status).to be_success, stderr
      output = File.read(File.join(rendered, "us-east-1/prod/orange/app/app-cm.yaml"), encoding: Encoding::UTF_8)
      expect(YAML.safe_load(output)).to eq("kind" => "ConfigMap", "data" => { "summary" => "a — b" })
    end
  end

  it "exits non-zero on invalid --jsonnet-engine" do
    Dir.mktmpdir do |dir|
      templates = File.join(dir, "templates")
      rendered = File.join(dir, "rendered")
      FileUtils.mkdir_p(templates)
      File.write(File.join(templates, "definitions.yaml"), {}.to_yaml)

      _, stderr, status = Open3.capture3(
        RbConfig.ruby, exe, "--no-fork", "--jsonnet-engine=invalid", "--rendered-directory=#{rendered}", templates
      )

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("Invalid jsonnet_engine")
    end
  end
end
