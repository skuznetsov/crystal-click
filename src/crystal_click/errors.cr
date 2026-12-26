module CrystalClick
  # Base exception for SDK failures. Transport, server and application errors
  # can also be retained as causes or in operation outcomes.
  class Error < Exception
  end

  # A supplied part path or metadata does not identify an admissible part.
  class InvalidPartError < Error
  end

  # A format, type or physical layout lies outside the supported profile.
  class UnsupportedFormatError < Error
  end

  # Part contents or metadata violate the expected physical structure.
  class CorruptPartError < Error
  end

  # A requested position or range is outside the available data.
  class BoundsError < Error
  end
end
