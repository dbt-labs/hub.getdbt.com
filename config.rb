require 'yaml'
require 'open-uri'

class Middleman::Util::EnhancedHash
    # Mila: Looked into Hashie::Mash's source code where this class is
    # defined (Middleman merely mixes it in). disable_warnings is the
    # advertised way to turn off key conflict warnings which we probably
    # cannot avoid in this project -- each package we host includes a file
    # named index.json which is treated as a property. This in turn
    # conflicts with Ruby's builtin [] (Array#index) method
    disable_warnings
end

ignore 'www.getdbt.com/'
ignore 'source/img'

set :js_dir, 'javascripts'
set :images_dir, 'img'

activate :directory_indexes

activate :autoprefixer do |prefix|
  prefix.browsers = "last 2 versions"
end

# Shared helper methods available to both config and templates
module SiteHelpers
  # OpenAPI spec helpers for the /api docs page
  def pretty_json(obj)
    JSON.pretty_generate(JSON.parse(obj.to_json)).gsub(/\[\n\s*\]/, '[]').gsub(/\{\n\s*\}/, '{}')
  end

  def openapi_spec
    @openapi_spec ||= YAML.load_file(File.join(__dir__, 'source/api/v1/openapi.yaml'))
  end

  def openapi_resolve(schema)
    return schema unless schema.is_a?(Hash) && schema['$ref']
    openapi_resolve(schema['$ref'].split('/')[1..].reduce(openapi_spec) { |node, key| node[key] })
  end

  def openapi_type(schema)
    return schema['$ref'].split('/').last if schema['$ref']
    return 'empty object' if schema['maxProperties'] == 0
    variants = schema['oneOf'] || schema['anyOf']
    return variants.map { |s| openapi_type(s) }.uniq.join(' | ') if variants
    return schema['allOf'].map { |s| openapi_type(s) }.first if schema['allOf']
    types = Array(schema['type'])
    types.map { |t| t == 'array' ? "#{openapi_type(schema['items'] || {})}[]" : t }.join(' | ').then { |t| t.empty? ? 'any' : t }
  end

  def openapi_md(text)
    ERB::Util.html_escape(text.to_s.strip).gsub(/`([^`]+)`/, '<code>\\1</code>')
  end

  def openapi_type_label(schema)
    return "map of #{openapi_type(schema['additionalProperties'])}" if schema['additionalProperties'].is_a?(Hash)
    openapi_type(schema)
  end

  def openapi_nested_ref(schema, field_name = nil)
    candidates = [schema, schema['additionalProperties'], schema['items'], *schema['allOf'], *schema['anyOf'], *schema['oneOf']]
    ref = candidates.find { |c| c.is_a?(Hash) && c['$ref'] }
    return { 'name' => ref['$ref'].split('/').last, 'schema' => schema['allOf'] ? schema : openapi_resolve(ref) } if ref
    inline = [schema, schema['items']].find { |c| c.is_a?(Hash) && c['properties'] }
    inline && { 'name' => field_name, 'schema' => inline }
  end

  def openapi_operations
    @openapi_operations ||= openapi_spec['paths'].flat_map do |path, ops|
      ops.map do |method, op|
        params = op['parameters'] || []
        example_path = params.reduce(path) { |p, prm| p.sub("{#{prm['name']}}", prm['example'].to_s) }
        slug = op['operationId'].gsub(/([a-z])([A-Z])/, '\\1-\\2').downcase
        { 'slug' => slug, 'path' => path, 'method' => method.upcase, 'op' => op, 'example_path' => example_path }
      end
    end
  end

  def openapi_properties(schema)
    schema = openapi_resolve(schema)
    props = (schema['allOf'] || [schema]).map { |s| openapi_resolve(s)['properties'] || {} }.reduce({}, :merge)
    required = (schema['allOf'] || [schema]).flat_map { |s| openapi_resolve(s)['required'] || [] }
    props.map { |name, prop| [name, prop, required.include?(name)] }
  end

  def strip_leading_v(version)
    version.start_with?("v") ? version[1..-1] : version
  end

  def build_package(package, org, name)
    entry = package['index'].clone
    versions = package['versions']

    new_versions = {}
    versions.each do |version_num, version_data|
      version_num = strip_leading_v(version_num)
      version_data['version'] = strip_leading_v(version_data['version'])
      new_versions[version_num] = version_data
    end
    entry['versions'] = new_versions
    entry
  end

  def host_with_port
    [config[:host], optional_port].compact.join(':')
  end

  def optional_port
    config[:port] unless [80, 443].include? config[:port].to_i
  end

  def site_url
    config[:protocol] + host_with_port
  end

  def is_hidden(package, version)
    @app.data.blocklist.organizations.include?(package.namespace) || 
      @app.data.blocklist.packages.include?(package.namespace + "/" + package.name)
  end

  def is_latest(package, version)
    package.latest == version['version']
  end

  def is_valid_github_url(url)
    url.split("/tree/").length == 2 && url.split("/").length >= 5
  end

  def v2_compat_data(version)
    defined?(version.fusion_compatibility) && version.fusion_compatibility ? version.fusion_compatibility : nil
  end

  def require_dbt_version_defined?(version)
    rdv = version.require_dbt_version
    return false if rdv.nil?
    return false if rdv.is_a?(Array) && rdv.empty?
    return false if rdv.is_a?(String) && rdv.strip.empty?
    true
  end

  def is_require_dbt_version_v2_compatible(requirements)
    return false if requirements.nil?
    return false if requirements.is_a?(Array) && requirements.empty?
    return false if requirements.is_a?(String) && requirements.strip.empty?
    return false unless requirements.is_a?(Array) || requirements.is_a?(String)
    
    begin
      requirement = Gem::Requirement.new(requirements)
      dbt_2_0 = Gem::Version.new('2.0.0')
      requirement.satisfied_by?(dbt_2_0)
    rescue StandardError
      false
    end
  end

  def is_v2_parse_compatible(package, version_to_check = nil)
    # Returns true when parse_compatible == true but the package is NOT fully v2 compatible
    # (i.e., require_dbt_version doesn't satisfy >=2.0.0 and no manual verification)
    version = version_to_check ? version_to_check['version'] : package.latest
    return false unless package.versions && package.versions[version]

    version_data = package.versions[version]
    v2_compat = version_data['fusion_compatibility']

    return false unless v2_compat
    return false if v2_compat['manually_verified_compatible']
    return false if v2_compat['manually_verified_incompatible']
    return false unless v2_compat['parse_compatible'] == true

    !is_require_dbt_version_v2_compatible(version_data['require_dbt_version'])
  end

  def is_v2_compatible(package, version_to_check = nil)
    # If no version specified, check the latest
    version = version_to_check ? version_to_check['version'] : package.latest
    
    return false unless package.versions && package.versions[version]
    
    version_data = package.versions[version]
    v2_compat = version_data['fusion_compatibility']
    
    # 1. Always respect manually verified info first
    if v2_compat
      return true if v2_compat['manually_verified_compatible']
      return false if v2_compat['manually_verified_incompatible']
      
      # 2. Project must pass Parse conformance
      return false if v2_compat['parse_compatible'] == false
    end
    
    # 3. Check if require_dbt_version satisfies >= 2.0.0
    is_require_dbt_version_v2_compatible(version_data['require_dbt_version'])
  end
end

# Make helpers available in config scope
include SiteHelpers

def combine_packages(packages)
  package_map = {}
  packages.each do |org, org_packages|
    org_packages.each do |name, package|
      entry = build_package(package, org, name)
      qualified_name = "#{org}/#{name}"
      package_map[qualified_name] = entry
    end
  end
  package_map
end

set :package_index, combine_packages(@app.data.packages)

after_configuration do

  openapi_operations.each do |operation|
    proxy "/api/#{operation['slug']}/index.html",
          '/api/endpoint.template.html',
          :layout => 'layout',
          :locals => { :operation => operation }
  end

  proxy "/api/v1/packages.json",
        '/api/v1/raw.json',
        :content_type => 'application/json',
        :locals => {
          :json_data => @package_index
        }

  packages = combine_packages(@app.data.packages)
  packages.each do |package_name, package|
      proxy "/#{package_name}/latest/index.html",
            '/package.template.html',
            :content_type => 'text/html',
            :layout => 'layout',
            :locals => {
              :package => package,
              :version => package.versions[package.latest]
            }

      proxy "/#{package.namespace}/index.html",
            '/author.template.html',
            :content_type => 'text/html',
            :layout => 'layout',
            :locals => {
              :author => package.namespace
            }

      proxy "/api/v1/#{package_name}.json",
            '/api/v1/package.template.json',
            :content_type => 'application/json',
            :locals => {
              :package => package
            }

      redirect "#{package_name}/index.html", to: "/#{package_name}/latest/index.html"

      package.versions.each do |version, package_version|
        proxy "#{package_name}/#{version}/index.html",
              "/package.template.html",
              :layout => "layout",
              :content_type => 'text/html',
              :locals => {
                :package => package,
                :version => package_version
              }

        proxy "/api/v1/#{package_name}/#{version}.json",
              '/api/v1/raw.json',
              :content_type => 'application/json',
              :locals => {
                :json_data => package_version
              }
      end
  end
end

set :protocol, 'https://'
set :host, 'hub.getdbt.com'
set :port, 443

# Make helpers available to templates
helpers SiteHelpers

ignore '/package.template.html.erb'
ignore '/author.template.html.erb'
ignore '/api/v1/package.template.json.erb'
ignore '/api/v1/raw.json.erb'
ignore '/api/endpoint.template.html.erb'

activate :livereload

configure :development do
  set :host, '127.0.0.1'
  set :port, 35729
  set :protocol, 'http://'
end
