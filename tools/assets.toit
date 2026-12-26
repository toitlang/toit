// Copyright (C) 2022 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import system.assets

import cli
import host.file

import encoding.json
import encoding.ubjson
import encoding.tison

import .firmware show read-file write-file

OPTION-ASSETS       ::= "assets"
OPTION-OUTPUT       ::= "output"
OPTION-OUTPUT-SHORT ::= "o"

option-output ::= cli.OptionPath OPTION-OUTPUT
    --short-name=OPTION-OUTPUT-SHORT
    --help="Set the output assets file."

main arguments/List:
  root-cmd := build-command
  root-cmd.run arguments

build-command -> cli.Command:
  cmd := cli.Command "assets"
      --help="""
        Manipulate assets files.

        Asset files can be given to the firmware tool when installing a container.
        They can then be decoded by the container at runtime.

        Example:

            import system.assets

            main:
              decoded := assets.decode
              print decoded["my-asset"]
        """
      --options=[
        cli.OptionPath OPTION-ASSETS
            --short-name="e"
            --help="The assets to work on."
            --required
      ]
  cmd.add create-cmd
  cmd.add add-cmd
  cmd.add get-cmd
  cmd.add remove-cmd
  cmd.add list-cmd
  return cmd

create-cmd -> cli.Command:
  return cli.Command "create"
      --help="Create a new assets file."
      --run=:: create-assets it

create-assets invocation/cli.Invocation -> none:
  output-path := invocation[OPTION-ASSETS]
  store-assets output-path {:} --ui=invocation.cli.ui

add-cmd -> cli.Command:
  return cli.Command "add"
      --help="Add or update an asset with the given name."
      --options=[
        option-output,
        cli.OptionEnum "format" ["binary", "ubjson", "tison"]
            --default="binary"
            --help="The encoding format."

      ]
      --rest=[
        cli.Option "name"
            --required,
        cli.OptionPath "path"
            --required
      ]
      --run=:: add-asset it

add-asset invocation/cli.Invocation -> none:
  cli := invocation.cli
  ui := cli.ui
  name := invocation["name"]
  path := invocation["path"]
  asset := read-file path --ui=ui
  update-assets invocation: | entries/Map |
    if invocation["format"] != "binary":
      decoded := null
      exception := catch: decoded = json.decode asset
      // The asset can also be 'null' or 'false'.
      if exception:
        cli.ui.abort "Unable to decode '$path' as JSON. ($exception)"
      if invocation["format"] == "ubjson":
        asset = ubjson.encode decoded
      else if invocation["format"] == "tison":
        asset = tison.encode decoded
      else:
        unreachable
    entries[name] = asset

get-cmd -> cli.Command:
  return cli.Command "get"
      --help="Get the asset with the given name."
      --options=[
        cli.OptionEnum "format" ["auto", "binary", "ubjson", "tison"]
            --default="auto"
            --help="The encoding format.",
        cli.OptionPath "output"
            --short-name="o"
            --help="The name of the output file."
            --required,
      ]
      --rest=[
        cli.Option "name"
            --required,
      ]
      --run=:: get-asset it

get-asset invocation/cli.Invocation -> none:
  cli := invocation.cli
  ui := cli.ui
  input-path := invocation[OPTION-ASSETS]
  output-path := invocation["output"]
  name := invocation["name"]
  format := invocation["format"]
  entries := load-assets input-path --ui=ui
  entry := entries.get name
  if not entry:
    cli.ui.abort "No such asset: $name"
  content := entry
  exception := null
  if format == "auto":
    decoded := null
    catch: decoded = decoded or "$(json.stringify (tison.decode content))\n"
    catch: decoded = decoded or "$(json.stringify (ubjson.decode content))\n"
    catch: decoded = decoded or "$(json.stringify (json.decode content))\n"
    content = decoded or content
  else if format == "tison":
    exception = catch: content = "$(json.stringify (tison.decode content))\n"
  else if format == "ubjson":
    exception = catch: content = "$(json.stringify (ubjson.decode content))\n"
  if exception:
    cli.ui.abort "Failed to decode asset '$name' as $format.to-ascii-upper"
  write-file output-path --ui=ui: it.write content

remove-cmd -> cli.Command:
  return cli.Command "remove"
      --help="Remove the asset with the given name."
      --options=[ option-output ]
      --rest=[
        cli.Option "name"
            --required,
      ]
      --run=:: remove-asset it

remove-asset invocation/cli.Invocation -> none:
  ui := invocation.cli.ui
  name := invocation["name"]
  update-assets invocation: | entries/Map |
    if not entries.contains name:
      ui.emit --warning "No such asset: $name"
    entries.remove name

list-cmd -> cli.Command:
  return cli.Command "list"
      --help="Print all assets."
      --run=:: list-assets it

decode entry/Map content/ByteArray -> string:
  catch:
    entry["data"] = tison.decode content
    return "tison"
  catch:
    entry["data"] = ubjson.decode content
    return "ubjson"
  catch:
    entry["data"] = json.decode content
    return "json"
  return "binary"

list-assets invocation/cli.Invocation -> none:
  input-path := invocation[OPTION-ASSETS]
  entries := load-assets input-path --ui=invocation.cli.ui
  mapped := entries.map: | _ content/ByteArray |
    entry := { "size": content.size }
    entry["kind"] = decode entry content
    entry
  invocation.cli.ui.emit-map --result
      --title="Assets"
      mapped

update-assets invocation/cli.Invocation [block] -> none:
  input-path := invocation[OPTION-ASSETS]
  output-path := invocation[OPTION-OUTPUT]
  if not output-path: output-path = input-path

  ui := invocation.cli.ui

  existing := load-assets input-path --ui=ui
  block.call existing
  store-assets output-path existing --ui=ui

load-assets path/string --ui/cli.Ui -> Map:
  bytes := read-file path --ui=ui
  exception := catch: return assets.decode bytes
  ui.abort "Not a valid assets file: '$path' ($exception)."
  unreachable

store-assets path/string entries/Map --ui/cli.Ui -> none:
  bytes := assets.encode entries
  write-file path --ui=ui: it.write bytes
