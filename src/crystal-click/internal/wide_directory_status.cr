module CrystalClick
  {% if flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64)) || flag?(:darwin) && flag?(:aarch64) %}
    private lib WideDirectoryStatus
      # Crystal 1.21 lacks this binding. Keep fstatat on the directory
      # descriptor and inspect the link itself on every supported target.
      {% if LibC.has_constant?(:AT_SYMLINK_NOFOLLOW) %}
        AT_SYMLINK_NOFOLLOW = LibC::AT_SYMLINK_NOFOLLOW
      {% elsif flag?(:darwin) %}
        AT_SYMLINK_NOFOLLOW = 0x0020
      {% else %}
        AT_SYMLINK_NOFOLLOW = 0x0100
      {% end %}
      fun fstatat(fd : LibC::Int, name : LibC::Char*, stat : LibC::Stat*, flags : LibC::Int) : LibC::Int
    end
  {% end %}
end
