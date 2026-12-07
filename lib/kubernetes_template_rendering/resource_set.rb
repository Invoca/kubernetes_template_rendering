# frozen_string_literal: true

require_relative "resource"
require_relative "deploy_grouped_resource"
require_relative "placeholder_expander"

# This class points to the resources in a given template_directory for a given kubernetes_cluster_type like 'ops' or 'prod' or 'ci'.
# `config` contains the definitions found in `definitions_path`.
#   The output directory is resolved from the mutually-exclusive "directory" and "subdirectory" config:
#     "directory"    is a full pattern like "%{plain_region}/%{type}/%{color}/staging-ops".
#     "subdirectory" is a literal final segment appended to the base path -> "%{plain_region}/%{type}/%{color}/<subdirectory>".
#     when neither is given, output goes to the base path "%{plain_region}/%{type}/%{color}".
#   The config "regions", "colors" are the sets of regions and colors to render for.
# It renders into `rendered_directory`.
module KubernetesTemplateRendering
  class ResourceSet
    attr_reader :variables, :output_directory, :deploy_group_config, :omitted_resources,
                :template_directory, :target_output_directory, :regions, :colors,
                :definitions_path, :kubernetes_cluster_type, :variable_overrides,
                :source_repo, :spps

    def initialize(config:, template_directory:, rendered_directory:, definitions_path:, kubernetes_cluster_type:,
                   spp: false, spps: [], variable_overrides: {}, source_repo: nil)
      @spp                     = spp
      @variables               = config["variables"] || {}
      @deploy_group_config     = config["deploy_groups"]
      @omitted_resources       = config["omitted_resources"]
      @template_directory      = template_directory
      @target_output_directory = resolve_target_output_directory(config["directory"], config["subdirectory"])
      @regions                 = config["regions"] || []
      @colors                  = config["colors"] || []
      @rendered_directory      = rendered_directory
      @definitions_path        = definitions_path
      @kubernetes_cluster_type = kubernetes_cluster_type
      @variable_overrides      = variable_overrides
      @source_repo             = source_repo
      @resources               = {}
      @spps                    = Array(spps)

      if @kubernetes_cluster_type != "kube-platform"
        @target_output_directory.include?("%{plain_region}") or raise "#{@template_directory}: target_output_directory #{@target_output_directory} needs %{plain_region}"
      end
    end

    def normal_render(args)
      dynamic_output_directory? and raise "Directory must not be dynamic: #{target_output_directory}"

      variables["kubernetes_cluster_type"] = @kubernetes_cluster_type

      if (plain_region = variables["plain_region"])
        default_region_vars(plain_region)
      end

      output_directory = File.join(@rendered_directory, target_output_directory)
      render_create_directory(args, output_directory)
    end

    def render(args)
      @regions.any? or raise "#{template_directory}: must have at least one region"
      @colors.any? or raise "#{template_directory}: must have at least one color"

      variables["kubernetes_cluster_type"] = @kubernetes_cluster_type

      @regions.each do |plain_region|
        default_region_vars(plain_region)

        @colors.each do |c|
          variables["color"] = c
          output_directory = File.join(@rendered_directory, format(@target_output_directory, plain_region: plain_region, color: c, type: @kubernetes_cluster_type))
          render_create_directory(args, output_directory)
        end
      end
    end

    # Bounded reconcile scope roots for this entry, one per region × color.
    #
    # The sweep root is the entry's canonical base — `<region>/<cluster_type>/<color>` for a non-SPP
    # entry, or `<region>/<cluster_type>/<color>/spp/SPP-PLACEHOLDER` for an SPP one — independent of
    # how deep the `subdirectory:` nests. Anchoring at the canonical base (rather than the rendered
    # `output_directory`'s parent) keeps the sweep root fixed when a `subdirectory:` is renamed or
    # nested deeper, so leftovers at the old shallower path are still swept. The renderer validates
    # that the `output_directory` actually falls within this root before sweeping (an entry that
    # renders elsewhere — only reachable via the deprecated `directory:` field — is a hard error).
    #
    # Each scope also carries `spp:` (whether this entry is an SPP definition) and `spp_base_root:`
    # (the canonical `<region>/<cluster_type>/<color>/spp/SPP-PLACEHOLDER` prefix for that region ×
    # color) so the renderer can enforce the SPP layout guard before rendering.
    def reconcile_scopes
      @regions.flat_map do |plain_region|
        @colors.map do |c|
          output_directory = File.join(@rendered_directory, format(@target_output_directory, plain_region: plain_region, color: c, type: @kubernetes_cluster_type))
          base_path        = File.join(@rendered_directory, format(BASE_OUTPUT_DIRECTORY, plain_region: plain_region, color: c, type: @kubernetes_cluster_type))
          spp_base_root    = File.join(@rendered_directory, format(SPP_BASE_OUTPUT_DIRECTORY, plain_region: plain_region, color: c, type: @kubernetes_cluster_type))
          base_root        = @spp ? spp_base_root : base_path
          { base_root: base_root, output_directory: output_directory, spp: @spp, spp_base_root: spp_base_root }
        end
      end
    end

    def render_create_directory(args, output_directory)
      prune_directory(output_directory) if args.prune?
      create_directory(output_directory)
      puts "Rendering templates to: #{Color.magenta(output_directory)}"
      puts "Variable assignments:"
      variables.each { |k, v| puts "\t#{Color.magenta(k)}=#{Color.blue(v)}" }
      puts
      if omitted_resources
        puts "Omitted resources:"
        omitted_resources.each { |ot| puts "\t#{ot}" }
      end
      puts
      resources(output_directory).each do |resource|
        resource.render(args)
      end
      expand_placeholders(args, output_directory)
      puts
    end

    private

    # The output-directory pattern is resolved from the mutually-exclusive
    # `directory:` and `subdirectory:` config fields:
    #   directory only    -> the directory pattern, verbatim
    #   subdirectory only -> "%{plain_region}/%{type}/%{color}/<subdirectory>"
    #   neither           -> base path; "%{plain_region}/%{type}/%{color}", or the SPP base
    #                        "%{plain_region}/%{type}/%{color}/spp/SPP-PLACEHOLDER" for SPP definitions
    #   both              -> ArgumentError
    SPP_PLACEHOLDER = "SPP-PLACEHOLDER"
    BASE_OUTPUT_DIRECTORY = File.join("%{plain_region}", "%{type}", "%{color}")
    # SPP definitions render under an extra spp/SPP-PLACEHOLDER segment so each SPP
    # instance has a distinct, bounded path and the literal token survives for
    # downstream per-instance substitution.
    SPP_BASE_OUTPUT_DIRECTORY = File.join(BASE_OUTPUT_DIRECTORY, "spp", SPP_PLACEHOLDER)

    def resolve_target_output_directory(directory, subdirectory)
      if directory && subdirectory
        raise ArgumentError, "specify only one of 'directory:' or 'subdirectory:' in #{({ 'directory' => directory, 'subdirectory' => subdirectory }).inspect}"
      elsif directory
        warn_directory_deprecated(directory)
        directory
      elsif subdirectory
        File.join(base_output_directory, subdirectory)
      else
        base_output_directory
      end
    end

    # SPP definitions render under SPP_BASE_OUTPUT_DIRECTORY; everything else uses the standard base.
    def base_output_directory
      @spp ? SPP_BASE_OUTPUT_DIRECTORY : BASE_OUTPUT_DIRECTORY
    end

    # `directory:` is a deprecated legacy escape hatch. It is the only way to produce a
    # path that is not derived from the standard "%{plain_region}/%{type}/%{color}" layout,
    # which is unsafe for --reconcile stale-resource deletion (see ADR-0001). Warn on any use.
    def warn_directory_deprecated(directory)
      puts Color.brown("WARNING: #{@template_directory}: `directory:` is deprecated. " \
                       "Remove it to render into the standard #{base_output_directory} layout, " \
                       "or use `subdirectory:` instead. (got `directory: #{directory}`)")
    end

    CLOUD_REGION_TO_PROVIDER_AND_DATACENTER = {
      # Note: The names below should match RegionDiscovery from process_settings-production.
      # https://github.com/Invoca/process_settings-production/blob/main/settings/region_discovery/production_regions.yml
      "us-east-1"    => ['aws', "AWS-us-east-1"],
      "us-east-2"    => ['aws', "AWS-us-east-2"],
      "us-west-2"    => ['aws', "AWS-us-west-2"],
      "us-central1"  => ['gcp', "GCE-us-central1"],
      "us-west2"     => ['gcp', "GCE-us-west2"],
      "eu-central-1" => ['aws', "AWS-eu-central-1"],
      "eu-west-1"    => ['aws', "AWS-eu-west-1"],
      "eu-west-3"    => ['aws', "AWS-eu-west-3"],
      "europe-west4" => ['gcp', "GCE-europe-west4"],

      # other regions
      "us-east1"    => ['gcp', "GCE-us-east1"],
      "us-west1"    => ['gcp', "GCE-us-west1"],
      "local"       => ['',    "local"]
    }.freeze

    # The zone to use for failure-domain.beta.kubernetes.io/zone or topology.kubernetes.io/zone by DeployGroup
    AVAILABILITY_ZONE_FOR_DEPLOY_GROUP = {
      "us-east-1" => {
        "primary" => "us-east-1c",
        "secondary" => "us-east-1d",
        "tertiary" => "us-east-1b"
      },
      "us-east-2" => {
        "primary" => "us-east-2a",
        "secondary" => "us-east-2b",
        "tertiary" => "us-east-2c"
      },
      "us-west-2" => {
        "primary" => "us-west-2b",
        "secondary" => "us-west-2c",
        "tertiary" => "us-west-2d"
      },
      "us-central1" => {
        "primary" => "us-central1-a",
        "secondary" => "us-central1-b",
        "tertiary" => "us-central1-c"
      },
      "us-west2" => {
        "primary" => "us-west2-a",
        "secondary" => "us-west2-b",
        "tertiary" => "us-west2-c"
      },
      "eu-central-1" => {
        "primary" => "eu-central-1a",
        "secondary" => "eu-central-1b",
        "tertiary" => "eu-central-1c"
      },
      "eu-west-1" => {
        "primary" => "eu-west-1a",
        "secondary" => "eu-west-1b",
        "tertiary" => "eu-west-1c"
      },
      "eu-west-3" => {
        "primary" => "eu-west-3a",
        "secondary" => "eu-west-3b",
        "tertiary" => "eu-west-3c"
      },
      "europe-west4" => {
        "primary" => "europe-west4-a",
        "secondary" => "europe-west4-b",
        "tertiary" => "europe-west4-c"
      },
      "local" => {},
      "us-west1" => {},
      "us-east1" => {}
    }

    def default_region_vars(plain_region)
      variables.has_key?("region") and raise "replace region with plain_region"
      variables["plain_region"] = plain_region
      cloud_datacenter_and_provider = CLOUD_REGION_TO_PROVIDER_AND_DATACENTER[plain_region] or raise "no CLOUD_REGION_TO_PROVIDER_AND_DATACENTER entry found for #{plain_region.inspect}"
      variables["cloud_provider"], variables["cloud_datacenter"] = cloud_datacenter_and_provider
      variables["cloud_region"] = variables["cloud_datacenter"] # for compatibility with old resource files; cloud_datacenter is preferred now
      if plain_region == "local"
        variables["data_silo"] ||= "local"
      elsif plain_region.start_with?("us-")
        variables["data_silo"] ||= "us"
      end

      # cannot do ||= because we want to reset when plain_region changes
      variables["availability_zone_for_deploy_group"] = AVAILABILITY_ZONE_FOR_DEPLOY_GROUP[plain_region] or raise "no AVAILABILITY_ZONE_FOR_DEPLOY_GROUP mapping found for #{plain_region.inspect}"
    end

    def create_directory(directory)
      unless File.exist?(directory)
        puts <<~MESSAGE

          Directory #{Color.magenta(directory)} doesn't exist, #{Color.green('creating it')}

        MESSAGE
        FileUtils.mkdir_p(directory)
      end
    end

    def prune_directory(directory)
      if File.exist?(directory)
        puts <<~MESSAGE

          The `prune` flag is set to true, #{Color.green('pruning')} directory #{Color.magenta(directory)} before rendering

        MESSAGE
        FileUtils.rm_rf(directory)
      end
    end

    # Two orthogonal gates:
    #   @spps.empty?  - caller didn't pass --spp NAME; nothing to fan out to
    #   !@spp         - entry name is not SPP-shaped, so output_directory does not contain
    #                   SPP_PLACEHOLDER; gsub-based expansion would be a no-op that hits
    #                   --prune as a data-loss footgun (per_spp_dir collides with source).
    def expand_placeholders(args, output_directory)
      return if @spps.empty?
      return unless @spp

      @spps.each do |spp_name|
        per_spp_dir = output_directory.gsub(SPP_PLACEHOLDER, spp_name)
        prune_directory(per_spp_dir) if args.prune?
        puts "Expanding #{SPP_PLACEHOLDER} to #{Color.magenta(spp_name)}"
        PlaceholderExpander.expand!(
          source_directory: output_directory,
          target_name: spp_name,
          placeholder_token: SPP_PLACEHOLDER
        )
      end
    end

    def resources(output_directory)
      @resources[output_directory] ||= standard_resources(output_directory) + grouped_resources(output_directory)
    end

    def standard_resources(output_directory)
      standard_template_paths.map do |path|
        Resource.new(template_path: path, definitions_path:, variables:, output_directory:, variable_overrides:, source_repo:)
      end
    end

    def grouped_resources(output_directory)
      deploy_grouped_template_paths.map do |path|
        DeployGroupedResource.new(
          template_path: path,
          definitions_path: @definitions_path,
          variables: variables,
          output_directory: output_directory,
          groups_to_render: deploy_groups_to_render,
          template_path_exclusions: deploy_group_config["exclude_files"],
          group_variable_name: deploy_group_config["variable_name"],
          variable_overrides: variable_overrides,
          source_repo: source_repo
        )
      end
    end

    def standard_template_paths
      @standard_template_paths ||=
        (Dir[File.join(template_directory, "*.yaml.erb")] +
          Dir[File.join(template_directory, '*.jsonnet')]) -
        deploy_grouped_template_paths - omitted_resource_paths
    end

    def deploy_grouped_template_paths
      @deploy_grouped_template_paths ||=
        if deploy_group_config
          deploy_group_config["files"]&.map { |file| File.join(template_directory, file) } ||
            (Dir[File.join(template_directory, "*-deploy.yaml.erb")] + Dir[File.join(template_directory, "*-deploy.jsonnet")]) - omitted_resource_paths
        else
          []
        end
    end

    def omitted_resource_paths
      @omitted_resource_paths ||= omitted_resources&.map { |file| File.join(template_directory, file) } || []
    end

    def deploy_groups_to_render
      group_names = deploy_group_config["group_names"]
      if array_of_arrays?(group_names)
        first, *rest = group_names
        first.product(*rest).map { |group| group.join("-") }
      else
        group_names
      end
    end

    def array_of_arrays?(array)
      array.all? { |item| item.is_a?(Array) }
    end
  end
end
