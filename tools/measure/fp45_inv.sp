* FreePDK45 inverter reference: the device names calibreLVS.rul's DEVICE statements produce.
.SUBCKT inv A Y VDD GND
MP1 Y A VDD VDD PMOS_VTL W=0.3u L=0.05u
MN1 Y A GND GND NMOS_VTL W=0.2u L=0.05u
.ENDS inv
