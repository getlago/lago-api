# frozen_string_literal: true

require "digest"
require "fileutils"

module Scenarist
  # The loaded scenario files of a configuration, kept on disk between runs: a file found there is
  # neither parsed nor checked again.
  #
  #   Scenarist.configure(:shop, root: "spec/scenarios",
  #     cache: {dir: "tmp/cache/scenarios", depends_on: ["spec/support/shop/*.rb", -> { Order::STATES }]})
  #
  # An entry is found by the path and the content of the file, the code of this library, the Ruby version
  # and what `depends_on` lists. The library cannot know what the extensions of a configuration read at
  # load time, so `depends_on` names it: a text is a glob of files, whose content counts; anything that
  # answers `call` is called once, at the first load, and its result counts; any other value counts as it
  # is. A change to any of them loads every file again. An entry is never removed: the folder is deleted
  # to drop them.
  class Cache
    LIBRARY = File.join(__dir__, "**", "*.rb")

    def initialize(dir:, depends_on: [])
      @dir = File.expand_path(dir.to_s)
      @depends_on = Array(depends_on)
    end

    # Where the scenarios of a file with this content are kept.
    def path(file, source)
      File.join(@dir, "#{Digest::SHA256.hexdigest("#{version}\0#{File.expand_path(file)}\0#{source}")}.marshal")
    end

    def read(path)
      Marshal.load(File.binread(path)) # rubocop:disable Security/MarshalLoad -- written by `write`, in a local folder
    rescue SystemCallError, TypeError, ArgumentError, EOFError
      nil
    end

    # Written to a temporary file then renamed, so that a parallel run never reads half a file. The
    # scenarios go without their configuration, which holds code. A scenario that cannot be written,
    # because an extension put an object with code in a step, is loaded again at each run.
    def write(path, scenarios)
      content = Marshal.dump(scenarios.map { |scenario| scenario.dup.tap { |copy| copy.config = nil } })
      FileUtils.mkdir_p(@dir)
      temporary = "#{path}.#{Process.pid}.tmp"
      File.binwrite(temporary, content)
      File.rename(temporary, path)
    rescue SystemCallError, TypeError
      nil
    end

    private

    def version
      @version ||= Digest::SHA256.hexdigest([RUBY_VERSION, *files(LIBRARY), *@depends_on.flat_map { |item| dependency(item) }].join("\0"))
    end

    def dependency(item)
      case item
      when String then files(File.expand_path(item))
      else [(item.respond_to?(:call) ? item.call : item).inspect]
      end
    end

    # A glob that matches nothing is a mistake that would leave stale entries in use.
    def files(glob)
      paths = Dir[glob].select { |path| File.file?(path) }.sort
      raise ConfigurationError, "the cache depends on `#{glob}`, which matches no file" if paths.empty?

      paths.flat_map { |path| [path, File.read(path)] }
    end
  end
end
