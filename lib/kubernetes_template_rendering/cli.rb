# frozen_string_literal: true

require "json"

require_relative "template_directory_renderer"
require_relative "cli_arguments"
require_relative "jsonnet_template"
require_relative "variable_override_parser"

module KubernetesTemplateRendering
  class CLI
    DEFINITIONS_FILENAME = "definitions.yaml"

    Arguments = CLIArguments

    class << self
      def parse_and_render(options)
        # Templates are UTF-8; do not let a C/POSIX locale (common in CI) decode them as US-ASCII.
        Encoding.default_external = Encoding::UTF_8
        renderer, args = parse(options)

        renderer.render(args)
      end

      private

      def parse(options)
        args = Arguments.new

        parser = OptionParser.new do |op|
          op.banner = "Usage: #{$PROGRAM_NAME} --rendered-directory=<directory> <template directory>"

          op.on("--rendered-directory=RENDERED_DIRECTORY",     "set the directory where rendered output is written")                  { args.rendered_directory = _1 }
          op.on("--[no-]fork",                                 "disable/enable fork")                                                 { args.fork = _1 }
          op.on("--makeflags=MAKEFLAGS",                       "pass through makeflags so that we can infer fork preference from -j") { args.makeflags = _1 }
          op.on("--jsonnet_library_path=JSONNET_LIBRARY_PATH", "set the jsonnet library path")                                        { args.jsonnet_library_path = _1 }
          op.on("--jsonnet-engine=ENGINE",                     "set the jsonnet rendering engine (cpp, go, auto; default: cpp, env: KTR_JSONNET_ENGINE)") { args.jsonnet_engine = _1 }
          op.on("--cluster_type=CLUSTER_TYPE",                 "set the specific cluster type to render")                             { args.cluster_type = _1 }
          op.on("--region=REGION",                             "set the specific region to render")                                   { args.region = _1 }
          op.on("--color=COLOR",                               "set the specific color to render")                                    { args.color = _1 }
          op.on("--[no-]prune",                                "enable/disable pruning of untouched resources")                       { args.prune = _1 }
          op.on("--[no-]reconcile",                            "bounded post-render sweep of stale resources")                        { args.reconcile = _1 }
          op.on("--source-repo=SOURCE_REPO",                   "set the source repo for the rendered templates")                      { args.source_repo = _1 }
          op.on("--spp=NAME", "Staging Partial Platform target name to expand SPP-PLACEHOLDER output for (repeatable)") do |name|
            args.spps ||= []
            args.spps << name
          end
          op.on("--only=NAME", "render only the definitions.yaml entry with this exact top-level key (repeatable)") do |name|
            args.only ||= []
            args.only << name
          end

          op.on("--variable-override=KEY:VALUE", "override a variable value set within definitions.yaml (KEY may be a dotted path, e.g. components.webServer.hpa.minReplicas:2; escape literal dots as \\.)", Array) do |overrides|
            args.variable_overrides ||= {} # Initialize as a Hash
            overrides.each do |override|
              VariableOverrideParser.merge_override!(args.variable_overrides, override)
            end
          end

          op.on("--variable-override-json=JSON", "deep-merge a JSON object of variable overrides (repeatable; later flags win)") do |json|
            args.variable_overrides ||= {}
            VariableOverrideParser.merge_json!(args.variable_overrides, json)
          end

          op.on("-h", "--help") do
            puts op
            exit
          end
        end

        begin
          parser.parse!(options)
        rescue VariableOverrideParser::ParseError => ex
          STDERR.puts(ex.message)
          exit(1)
        end
        args.template_directory = options.first
        args.spps = (args.spps || []).uniq
        args.only = (args.only || []).uniq

        unless args.valid?
          STDERR.puts(parser)
          exit(1)
        end

        if args.reconcile? && args.prune?
          STDERR.puts("--reconcile and --prune are mutually exclusive")
          exit(1)
        end

        # --only renders a subset of entries, but reconcile sweeps the shared <region>/<type>/<color>
        # base root; the un-rendered siblings would look stale and be deleted. SPP targeting uses --spp
        # (which scopes reconcile to per-SPP subtrees), so --only + --reconcile is rejected outright.
        if args.reconcile? && args.only.any?
          STDERR.puts("--reconcile and --only are mutually exclusive")
          exit(1)
        end

        begin
          JsonnetTemplate.resolve_engine(args.jsonnet_engine)
        rescue ArgumentError => ex
          STDERR.puts(ex.message)
          exit(1)
        end

        if args.variable_overrides&.any?
          puts "Variable overrides (deep-merged after definitions.yaml): #{JSON.generate(args.variable_overrides)}"
        end

        [renderer_from_args(args), args]
      end

      def renderer_from_args(args)
        directories = template_directories(args.template_directory, DEFINITIONS_FILENAME)

        TemplateDirectoryRenderer.new(
          directories: directories,
          rendered_directory: args.rendered_directory,
          cluster_type: args.cluster_type,
          region: args.region,
          color: args.color,
          variable_overrides: args.variable_overrides,
          source_repo: args.source_repo,
          spps: args.spps,
          only: args.only,
          jsonnet_engine: args.jsonnet_engine
        )
      end

      def template_directories(template_directory, definitions_file)
        File.directory?(template_directory) or raise ArgumentError, "template directory not found--make sure to include templates/ prefix: #{template_directory}"
        directories = Dir["#{template_directory}/**/#{definitions_file}"]
        directories.map { |directory| File.dirname(directory) }
      end
    end
  end
end
