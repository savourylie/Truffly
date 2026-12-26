# Truffly FAQ

## Where can I download the beta?

v0.1.0-beta.1 has not shipped. You can [build the private alpha](../README.md) on macOS 14 or later. The planned beta will use manual installation. Automatic updates are disabled.

## Does Truffly need the internet?

Setup downloads roughly 865 MB of model files from Hugging Face. Once the model and local index are ready, you can search indexed local files offline. Cloud providers may need a connection to retrieve originals. Enabling cloud indexing can start downloads before you open a result.

## Which folders does it read?

During setup, Truffly checks common folders to estimate indexing time. You choose which folders to index. Review your selection in **Settings → Folders**. For a local-only trial, choose files stored outside synced folders.

## Can I keep DigUp installed?

Yes. Truffly uses separate preferences and builds its own index. Indexing the same folders twice uses additional disk space. Leave DigUp’s data in place.

## How do I remove Truffly?

Choose **Quit Truffly** from the menu bar, then move Truffly.app to the Trash. To discard the local index, model and logs, use Finder’s **Go → Go to Folder…** to locate `~/Library/Application Support/Truffly`. Check the path before moving that folder to the Trash. Reusing Truffly after removing its data requires setup and indexing again. Keep your original search folders.

[First search](../README.md) · [Troubleshooting](TROUBLESHOOTING.md)
