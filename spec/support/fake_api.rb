# Base for the fake external APIs that WebMock serves with `to_rack`. It
# offers the few Sinatra helpers the fakes use (`get`, `post`, `params`,
# `content_type`, `attachment` and `halt`) because Sinatra's security fixes
# need Rack 3, and Sidekiq 6 holds the app on Rack 2.
class FakeApi
  Route = Data.define(:verb, :pattern, :action)

  # Sinatra's answer to a request no route matches, in the test mode CI ran it in
  NOT_FOUND = [404, { "Content-Type" => "text/html;charset=utf-8" }.freeze, ["<h1>Not Found</h1>"].freeze].freeze

  class << self
    def call(env)
      new(env).call
    end

    def routes
      @routes ||= []
    end

    def get(path, &action)
      add_route("GET", path, action)
    end

    def post(path, &action)
      add_route("POST", path, action)
    end

    private

    def add_route(verb, path, action)
      routes << Route.new(verb:, pattern: path_pattern(path), action:)
    end

    # Each `:name` matches a single path segment, as it did in Sinatra
    def path_pattern(path)
      named_segments = Regexp.escape(path).gsub(/:(\w+)/, '(?<\1>[^/?#]+)')
      /\A#{named_segments}\z/
    end
  end

  attr_reader :request, :response

  def initialize(env)
    @request = Rack::Request.new(env)
    @response = Rack::Response.new
  end

  def call
    return NOT_FOUND unless route # a request no route matches must still fail visibly

    # A route that falls through every case returns nil, which Sinatra sent as an empty 200
    catch(:halt) { response.write(instance_exec(&route.action).to_s) }
    response.finish
  end

  def params
    @params ||= build_params
  end

  def content_type(type)
    response.content_type = type.is_a?(Symbol) ? Rack::Mime.mime_type(".#{type}") : type
  end

  # Sinatra kept only the base name and escaped characters that would break the header
  def attachment(filename)
    safe_filename = File.basename(filename).gsub(/["\r\n]/, '"' => "%22", "\r" => "%0D", "\n" => "%0A")
    response["Content-Disposition"] = %(attachment; filename="#{safe_filename}")
  end

  def halt(status)
    response.status = status
    throw :halt
  end

  private

  def route
    @route ||= find_route
  end

  def find_route
    self.class.routes.find do |candidate|
      candidate.verb == request.request_method && candidate.pattern.match?(request.path_info)
    end
  end

  # Path parameters arrive decoded, as they did in Sinatra
  def build_params
    captures = route.pattern.match(request.path_info).named_captures
    path_params = captures.transform_values { |value| Rack::Utils.unescape_path(value) }
    request.params.merge(path_params).with_indifferent_access
  end
end
