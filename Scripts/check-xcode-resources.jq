# Follow the application target's Copy Bundle Resources references.
# A file in the navigator or the test target alone does not ship in the app.
.objects as $objects
| $objects[.rootObject] as $project
| [ $project.targets[] | $objects[.]
    | select(.name == "BlurFollow" and .productType == "com.apple.product-type.application")
  ] as $apps
| [ $objects[$project.mainGroup].children[] | $objects[.]
    | select(.isa == "PBXGroup" and .sourceTree == "<group>" and .path == "BlurFollow")
    | .children[] | $objects[.]
    | select(.isa == "PBXGroup" and .sourceTree == "<group>" and .path == "Resources")
    | .children[]
  ] as $sourceFiles
| [ $apps[].buildPhases[] | $objects[.]
    | select(.isa == "PBXResourcesBuildPhase")
    | .files[] | $objects[.].fileRef as $ref
    | select($sourceFiles | index($ref) != null) | $objects[$ref]
    | select(.sourceTree == "<group>")
  ] as $resources
| def hasFile($file):
    [ $resources[] | select(.isa == "PBXFileReference" and .path == $file) ] | length == 1;
  def hasTable($table):
    [ $resources[] | select(.isa == "PBXVariantGroup" and .name == $table) ] as $groups
    | ($groups | length) == 1
      and ([ $groups[].children[] | $objects[.] | [.isa, .sourceTree, .name, .path] ] | sort)
        == [["PBXFileReference", "<group>", "en", "en.lproj/" + $table],
            ["PBXFileReference", "<group>", "ja", "ja.lproj/" + $table]];
  ($apps | length) == 1
  and $project.developmentRegion == "ja"
  and ($project.knownRegions | type == "array" and index("ja") != null and index("en") != null)
  and hasTable("Localizable.strings")
  and hasTable("InfoPlist.strings")
  and hasFile("PrivacyInfo.xcprivacy")
  and hasFile("Assets.xcassets")
