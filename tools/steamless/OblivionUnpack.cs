// SteamStub variant 2.1 helper for The Elder Scrolls IV: Oblivion 1.2.0416.
//
// The 2009 Oblivion Steam build ships a SteamDRMP.dll whose offset table leaves the code-section
// pointer at zero (the section is not encrypted and no stolen bytes are used). Steamless 3.1.0.5's
// Variant21.x86 unpacker reads that zero, resolves it to an invalid section and throws
// ArgumentOutOfRangeException at SectionData[-1]. This helper drives the same Steamless steps, but
// when the decoded code-section VA does not point inside the image it pins it to .text (which is
// exactly the section the real SteamStub stub uses for this build), then rebuilds the PE.
//
// It is compiled on demand by quick-install.sh against the SHA-256-pinned Steamless release:
//   mcs -out:oblivion-unpack.exe -r:Steamless.API.dll -r:Steamless.Unpacker.Variant21.x86.dll \
//       tools/steamless/OblivionUnpack.cs
// and invoked as:
//   mono oblivion-unpack.exe <packed.exe> <Steamless.Unpacker.Variant21.x86.dll>
//
// Arguments: <packed.exe> <variant21.dll>

using System;
using System.Collections.Generic;
using System.Reflection;
using Steamless.API.Events;
using Steamless.API.Model;
using Steamless.API.PE32;
using Steamless.API.Services;

internal static class OblivionSteamStubUnpack
{
    private static void Invoke(object target, string name, params object[] args)
    {
        MethodInfo method = target.GetType().GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic);
        if (method == null) throw new InvalidOperationException("Steamless method not found: " + name);
        object result = method.Invoke(target, args);
        Console.WriteLine("[oblivion-unpack] " + name + " -> " + result);
        if (result is bool ok && !ok) throw new InvalidOperationException(name + " failed");
    }

    private static int Main(string[] args)
    {
        if (args.Length < 2)
        {
            Console.Error.WriteLine("usage: oblivion-unpack <packed.exe> <Steamless.Unpacker.Variant21.x86.dll>");
            return 2;
        }

        string path = args[0];
        Assembly plugin = Assembly.LoadFrom(args[1]);
        Type mainType = plugin.GetType("Steamless.Unpacker.Variant21.x86.Main");
        if (mainType == null) throw new InvalidOperationException("Steamless variant 2.1 type not found");

        object unpacker = Activator.CreateInstance(mainType);
        var logging = new LoggingService();
        logging.AddLogMessage += delegate(object sender, LogMessageEventArgs e) { Console.WriteLine("[steamless] " + e.Message); };
        mainType.GetMethod("Initialize").Invoke(unpacker, new object[] { logging });

        var options = new SteamlessOptions { VerboseOutput = true, DontRealignSections = false };
        var file = new Pe32File(path);
        if (!file.Parse(path)) { Console.Error.WriteLine("failed to parse " + path); return 1; }

        mainType.GetProperty("File", BindingFlags.Instance | BindingFlags.NonPublic).SetValue(unpacker, file);
        mainType.GetProperty("Options", BindingFlags.Instance | BindingFlags.NonPublic).SetValue(unpacker, options);

        Invoke(unpacker, "Step1");
        Invoke(unpacker, "Step2");
        Invoke(unpacker, "Step3");
        Invoke(unpacker, "Step4");

        byte[] payload = (byte[])mainType.GetProperty("PayloadData").GetValue(unpacker);
        var offsets = (List<int>)mainType.GetProperty("SteamDrmpOffsets").GetValue(unpacker);

        uint imageBase = file.NtHeaders.OptionalHeader.ImageBase;
        uint imageEnd = imageBase + file.NtHeaders.OptionalHeader.SizeOfImage;
        uint codeSectionVa = BitConverter.ToUInt32(payload, offsets[3]);
        var text = file.GetSection(".text");
        if (!text.IsValid) throw new InvalidOperationException("no .text section in " + path);

        if (codeSectionVa < imageBase || codeSectionVa >= imageEnd)
        {
            uint textVa = imageBase + text.VirtualAddress;
            Console.WriteLine(string.Format(
                "[oblivion-unpack] SteamDRMP code-section VA is {0:x8} (outside image); linking .text at {1:x8}",
                codeSectionVa, textVa));
            BitConverter.GetBytes(textVa).CopyTo(payload, offsets[3]);
        }

        Invoke(unpacker, "Step5");
        Invoke(unpacker, "Step6");
        Console.WriteLine("[oblivion-unpack] wrote " + path + ".unpacked.exe");
        return 0;
    }
}
