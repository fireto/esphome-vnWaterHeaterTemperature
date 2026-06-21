#!/bin/bash
# script for generating main and sensor configuration files for temperature sensors
# based on provided map file

set -euo pipefail

configDir="include"
sensorOutputFile="tempMeterSensors.yml"
calibrationOutputFile="tempMeterCalibration.yml"
mainOutputFile="tempMeterMain.yml"
mainTemplateFile="tempmeter.yml.template"
deviceName="tempmeter"

#######################################
# Displays usage information for the script
# Arguments:
#   None
# Outputs:
#   Writes usage instructions to stdout
#######################################
function usage(){
    echo "Usage:"
    echo "$0 -c <config_map_filename> [-d device_name] [-m main_output_file] [-s sensors_output_file] [-k] [-f]"
    echo
    echo "  -k  generate per-sensor calibration offset entities and enable the offset filter"
    echo "  -f  force overwrite of existing output files without prompting"
    echo
    echo "example:"
    echo "$0 -c ./config-h1env1.map"
    echo "$0 -c ./config-h1env1.map -d h1env1 -m h1env1-main.yml -k -f"
}

#######################################
# Generates sensor configuration entries and (optionally) calibration settings
# from a provided map file
# Globals:
#   None
# Arguments:
#   $1 - Input map file path
#   $2 - Output sensors configuration file path
#   $3 - Output calibration configuration file path; empty disables calibration
# Outputs:
#   Writes sensor (and, when enabled, calibration) configurations to the files
#######################################
function genSensorEntries() {
    local mapFile="$1"
    local sensorFile="$2"
    local calibrationFile="${3:-}"   # empty => calibration disabled

    mkdir -p "$(dirname "$sensorFile")"
    true > "$sensorFile"
    if [ -n "$calibrationFile" ]
        then
            mkdir -p "$(dirname "$calibrationFile")"
            true > "$calibrationFile"
    fi

    while read -r sensorName sensorAddress busId _
      do
        # the offset filter references the calibration number entity,
        # so only emit it (uncommented) when calibration is enabled
        local offsetLine="    # - offset: !lambda return id(${sensorName}_calibration).state;"
        if [ -n "$calibrationFile" ]
            then
                offsetLine="    - offset: !lambda return id(${sensorName}_calibration).state;"
        fi

        tee -a "$sensorFile" << EOF
# Temperature sensor: $sensorName
- platform: dallas_temp
  address: $sensorAddress
  name: $sensorName
  update_interval: \${updateInterval}
  one_wire_id: $busId
  device_class: temperature
  state_class: measurement
  unit_of_measurement: °C
  accuracy_decimals: 1
  filters:
    - filter_out: NaN
    - median:
        window_size: 7
        send_every: 4
        send_first_at: 3
$offsetLine

EOF

        if [ -n "$calibrationFile" ]
            then
                tee -a "$calibrationFile" << EOF
# Calibration for sensor: $sensorName
- platform: template
  name: "$sensorName calibration"
  id: ${sensorName}_calibration
  min_value: -1.0
  max_value: 1.0
  step: 0.1
  icon: 'mdi:thermometer-lines'
  restore_value: true
  initial_value: 0.0
  optimistic: true
  unit_of_measurement: '°C'

EOF
        fi

## strip comments from config file:
# <(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$configfile")
    done < <(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$mapFile")
}

function replaceBusIds () {
    local configMapFile="$1"
    local mainFile="$2"
    local maxBuses=4   # number of one_wire bus blocks defined in the template
    local i=1
    # assign each unique bus id from the map (alphabetically) to a GPIO pin
    for bus in $(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$configMapFile"|awk '{print $3}'|sort|uniq)
        do
            if [ "$i" -gt "$maxBuses" ]; then
                echo "Warning: map defines more than $maxBuses unique buses; '$bus' has no one_wire block in the template and its sensors will fail to compile." >&2
                break
            fi
            sed -i "s|replaceMeWithBusId${i}|$bus|g" "$mainFile"
            ((i++))
    done
    # drop any one_wire bus blocks that were not assigned to a sensor
    while [ "$i" -le "$maxBuses" ]
        do
            sed -i "/# bus ${i} connected/,/id: replaceMeWithBusId${i}/d" "$mainFile"
            ((i++))
    done
}

# check if input variables are provided, exit if not
if [ $# -eq 0 ] ; then
        usage
        exit 1
fi

# Initialize variables (empty defaults so `set -u` is satisfied when flags are omitted)
sensorOutFile=""
mainOutFile=""
configMap=""
devOutName=""
forceFlag=false
calibrationFlag=false

# Read command line options
OPTIND=1         # Reset in case getopts has been used previously in the shell.
while getopts ":hkc:d:s:m:f" opt; do
    case "$opt" in
    c)  configMap="$OPTARG"
        ;;
    d)  devOutName="$OPTARG"
        ;;
    s)  sensorOutFile="$OPTARG"
        ;;
    m)  mainOutFile="$OPTARG"
        ;;
    f)  forceFlag=true
        ;;
    k)  calibrationFlag=true
        ;;
    h)  usage
        exit 0
        ;;
    :)  echo "Option -$OPTARG requires an argument." >&2
        usage
        exit 2
        ;;
    *)  echo "Invalid option: -$OPTARG" >&2
        usage
        exit 2
        ;;
    esac
done
shift $((OPTIND-1))

# If configmap is not provided, exit
if [ -z "$configMap" ]
    then
        echo "Configuration map file not provided" >&2
        usage
        exit 3
fi

# Validate that required input files exist and are readable
if [ ! -r "$configMap" ]
    then
        echo "Configuration map file not found or not readable: $configMap" >&2
        exit 3
fi
if [ ! -r "$mainTemplateFile" ]
    then
        echo "Main template file not found or not readable: $mainTemplateFile" >&2
        exit 3
fi

#check if (devicename|sensor) output filename is provided, if yes, overwrite the default
[ -z "$devOutName" ] || deviceName="$devOutName"
[ -z "$sensorOutFile" ] || sensorOutputFile="$sensorOutFile"

# assemble output files full paths
sensorOutputPath="$configDir/$deviceName-$sensorOutputFile"
calibrationOutputPath="$configDir/$deviceName-$calibrationOutputFile"
# -m sets the main output path verbatim; otherwise default to "<device>-<default>"
if [ -n "$mainOutFile" ]
    then
        mainOuputPath="$mainOutFile"
    else
        mainOuputPath="$deviceName-$mainOutputFile"
fi
# ensure the main output directory exists (-m may point into a subdirectory)
mkdir -p "$(dirname "$mainOuputPath")"

# calibration output path passed to genSensorEntries only when -k is set (empty disables it)
calibrationArg=""
if $calibrationFlag
    then
        calibrationArg="$calibrationOutputPath"
fi

## debug output of variables
# echo "sensorOutFile=$sensorOutFile"
# echo "sensorOutputFile=$sensorOutputFile"
# echo "sensorOutputPath=$sensorOutputPath"
# echo "calibrationOutputFile=$calibrationOutputFile"
# echo "calibrationOutputPath=$calibrationOutputPath"
# echo "mainOuputPath=$mainOuputPath"
# echo "deviceName=$deviceName"
# echo "configMap=$configMap"

# check if config overwrite is forced
if $forceFlag
    then
        # overwrite forced, generate file
        # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
        genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg"
        cp -f "$mainTemplateFile" "$mainOuputPath"
    else
        # check if sensors config file exist and not empty, if yes - ask for overwrite
        if [ -s "$sensorOutputPath" ]
            then
                # ask confirmation for file overwrite
                read -p "$sensorOutputPath exists and it's not empty. Are you sure you want to overwrite it? (y/n) :" -n 1 -r
                echo
                if [[ $REPLY =~ ^[Yy]$ ]]
                    then
                        # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
                        genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg"
                fi
            else
                # if file does not exists or empty, generate it
                # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
                genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg"
        fi

        # check if main config file exist and not empty, if yes - ask for overwrite
        if [ -s "$mainOuputPath" ]
            then
                # ask confirmation for file overwrite
                read -p "$mainOuputPath exists and it's not empty. Are you sure you want to overwrite it? (y/n) :" -n 1 -r
                echo
                if [[ $REPLY =~ ^[Yy]$ ]]
                    then
                        cp -f "$mainTemplateFile" "$mainOuputPath"
                fi
            else
                # if file does not exists or empty, generate it
                cp "$mainTemplateFile" "$mainOuputPath"
        fi
fi

# replace device name and config file paths in the generated main controller configuration
sed -i "s|replaceMeWithDeviceName|$deviceName|g" "$mainOuputPath"
sed -i "s|replaceMeWithSensorsDefinitionPath|$sensorOutputPath|g" "$mainOuputPath"

# enable or strip the calibration number-entity include block in the main config
if $calibrationFlag
    then
        # uncomment the placeholder block and wire in the calibration file path
        sed -i 's|^#number:|number:|; s|^#  !include replaceMeWithCalibrationsDefinitionPath|  !include replaceMeWithCalibrationsDefinitionPath|' "$mainOuputPath"
        sed -i "s|replaceMeWithCalibrationsDefinitionPath|$calibrationOutputPath|g" "$mainOuputPath"
    else
        # remove the commented calibration placeholder block entirely
        sed -i '/calibration number entities/d; /replaceMeWithCalibrationsDefinitionPath/d; /^#number:/d' "$mainOuputPath"
fi

# replace bus IDs in the generated main controller configuration
replaceBusIds "$configMap" "$mainOuputPath"