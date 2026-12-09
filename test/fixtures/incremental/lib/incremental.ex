defmodule Incremental do
  defprotocol Shape do
    def area(shape)
  end

  defimpl Shape, for: Map do
    def area(map), do: map.width * map.height
  end
end
